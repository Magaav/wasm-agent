import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawnSync} from 'node:child_process';

const root=fs.mkdtempSync(path.join(os.tmpdir(),'wa-verify-install-'));
const tree=path.join(root,'source'),install=path.join(root,'install'),home=path.join(root,'home'),mock=path.join(root,'mock-bin');
const procRoot=path.join(root,'proc');
const verifier=path.resolve('scripts/verify-install.sh');
let checks=0;
function check(value,label){assert.ok(value,label);checks++;}
function run(program,args,cwd=tree,env=process.env){const r=spawnSync(program,args,{cwd,env,encoding:'utf8',windowsHide:true});assert.equal(r.status,0,r.stderr||r.stdout);return r.stdout.trim();}
const git=(...args)=>run('git',args);
const writeExec=(file,content)=>{fs.mkdirSync(path.dirname(file),{recursive:true});fs.writeFileSync(file,content);fs.chmodSync(file,0o755);};
function verify(overrides={}){
  // The host's own service never answers for the fixture: a host running a real node (openclaw, 30/10) or any
  // process that happens to be pid 1234 was read through /proc and the systemd unit. The synthetic /proc
  // says pid 1234 (the mocked listener) runs this fixture's install; no unit is installed.
  // `overrides` is the one thing a scenario changes about this machine: its PATH, or which /proc it has.
  const env={...process.env,HOME:home,USERPROFILE:home,WA_INSTALL_DIR:install,WA_DEPLOY_ROOT:tree,WASM_AGENT_HOME:undefined,
    WA_PROC_ROOT:procRoot,WA_SERVICE_UNIT_FILE:path.join(mock,'no-such.service'),WA_SERVICE_PID:'0',
    PATH:`${mock}${path.delimiter}${process.env.PATH}`,...overrides};
  const r=spawnSync('bash',[verifier,'--json'],{cwd:tree,env,encoding:'utf8',windowsHide:true});
  const result=JSON.parse(r.stdout.trim());
  return {status:r.status,result};
}
try {
  fs.mkdirSync(tree,{recursive:true});fs.mkdirSync(install,{recursive:true});fs.mkdirSync(home,{recursive:true});fs.mkdirSync(mock,{recursive:true});
  git('init','-q','--initial-branch=main');git('config','user.name','verify fixture');git('config','user.email','verify@example.invalid');git('config','core.hooksPath',path.join(root,'no-hooks'));
  const shipped=['scripts/deploy.sh','scripts/upgrade.sh','scripts/measure-sentinel-io.ps1','scripts/codemode-build.mjs','scripts/check-embedded-runtime.lua','skills/self-update/SKILL.md','skills/git-orchestrator/SKILL.md','skills/git-orchestrator/scripts/audit.mjs'];
  for(const rel of shipped){const source=path.resolve(rel);const dest=path.join(tree,rel);fs.mkdirSync(path.dirname(dest),{recursive:true});fs.copyFileSync(source,dest);}
  git('add','.');git('commit','-qm','source fixture');
  for(const rel of shipped){
    const dest=rel.startsWith('skills/')?path.join(home,'.wasm-agent',rel):path.join(install,rel);
    fs.mkdirSync(path.dirname(dest),{recursive:true});fs.copyFileSync(path.join(tree,rel),dest);
  }
  for(const [rel,installed] of [['rust/target/release/wa',path.join(install,'wa')]]){
    const source=path.join(tree,rel);fs.mkdirSync(path.dirname(source),{recursive:true});fs.writeFileSync(source,`fixture binary: ${rel}\n`);fs.chmodSync(source,0o755);
    fs.copyFileSync(source,installed);fs.chmodSync(installed,0o755);
  }
  const sentinelBuild=path.join(tree,'rust/wa-sentinel/target/release/wa-sentinel');
  writeExec(sentinelBuild,'#!/usr/bin/env bash\necho "sentinel: watching (pid 5678)"; echo "requests: readable"\n');
  fs.copyFileSync(sentinelBuild,path.join(install,'wa-sentinel'));
  git('add','.');git('commit','-qm','built artifact fixture');
  fs.writeFileSync(path.join(tree,'scripts/deploy-shipped.json'),JSON.stringify({schema:1,files:shipped.filter(rel=>rel.startsWith('scripts/')),globs:[],wave_closure_files:[]},null,2));
  git('add','.');git('commit','-qm','parts declaration');
  // A node with a checkout may also say how far behind main it is; that row is a NOTE, so it is made answerable
  // here rather than skipped (a skipped row in the consistent fixture would hide a real skip).
  try{git('update-ref','refs/remotes/origin/main','HEAD');}catch{}
  const installedCommit=git('rev-parse','--short','HEAD');
  const manifestWrite=spawnSync('bash',['-c','. '+JSON.stringify(path.resolve('scripts/lib/shipped-manifest.sh'))+' && wa_shipped_manifest_write "$1" "$2" "$3" "$4" node ""','manifest-writer',tree,install,path.join(home,'.wasm-agent'),git('rev-parse','HEAD')],{cwd:tree,env:{...process.env,WA_SHIPPED_PROGRAMS:'wa wa-sentinel',WA_SHIPPED_LUA:'0'},encoding:'utf8',windowsHide:true});
  check(manifestWrite.status===0,`the parts manifest is written from the install: ${manifestWrite.stderr||manifestWrite.stdout}`);
  check(fs.readFileSync(path.join(install,'shipped.txt'),'utf8').startsWith('commit '+git('rev-parse','HEAD')),'the manifest names the commit it belongs to');

  // THE PARTS MANIFEST (mission an-install-is-one-commit, 02/12): the verifier compares the install with the commit
  // installed.txt names - <install>/shipped.txt - and never with a worktree. The fixture declares the parts this
  // commit ships in the same file a real tree uses (scripts/deploy-shipped.json) and writes the manifest with the
  // real writer, so what is exercised below is the owner of the contract, not a hand-made list.
  const hash=file=>crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
  const nodeHash=hash(path.join(install,'wa')), sentinelHash=hash(path.join(install,'wa-sentinel'));
  // The record a deploy writes, and the deploy's own verdict beside it. `at=` is what lets the verdict be
  // compared with the record (see the verdict check below): the record is written EARLY, so the verdict has
  // to be newer than it to be about this deploy.
  const finalRecord=(at='2026-10-02T19:30:02Z')=>`commit=${installedCommit}\nbranch=main\ndirty=0\nsha256=${nodeHash}\nsentinel_sha256=${sentinelHash}\ninstall_dir=${install}\nsource_provenance=clean-built-by-deploy\nrecord_role=final\nvia=deploy.sh\nat=${at}\nreason=fixture deploy\n`;
  const verdict=(at,ok,detail)=>`{"ok":${ok},"commit":"${installedCommit}","detail":"${detail}","at":"${at}"}\n`;
  const VERDICT=path.join(install,'deploy-result.json');
  fs.writeFileSync(path.join(install,'installed.txt'),finalRecord());
  fs.writeFileSync(VERDICT,verdict('2026-10-02T19:31:00Z',true,'installed the fixture node'));
  fs.writeFileSync(path.join(install,'serve.pid'),'1234');

  fs.mkdirSync(path.join(procRoot,'1234'),{recursive:true});fs.writeFileSync(path.join(procRoot,'1234','exe'),path.join(install,'wa')+'\n');
  // AND THE SYNTHETIC /proc ANSWERS "WHO LISTENS ON 8799" THE WAY A REAL ONE DOES (lesson les-f74ed81fd1cd):
  // /proc/net/tcp names the listening socket by inode and pid 1234 holds that inode as fd 3, so the fixture can
  // be verified without the mocked `ss` - which is the dependency being removed. 8799 is 0x225F, read as the
  // second half of the local address; `0A` is the LISTEN state and column 10 the inode.
  fs.mkdirSync(path.join(procRoot,'net'),{recursive:true});
  fs.writeFileSync(path.join(procRoot,'net','tcp'),
    '  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n'+
    '   0: 0100007F:225F 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 4242 1 0000000000000000 100 0 0 10 0\n');
  fs.mkdirSync(path.join(procRoot,'1234','fd'),{recursive:true});
  fs.symlinkSync('socket:[4242]',path.join(procRoot,'1234','fd','3'));
  // THE NODE'S OWN WAKE STATE IS PART OF WHAT AN INSTALL IS JUDGED ON (r8c item G, approved 24/11): the fixture's
  // node answers a REAL /health shape, and a dead loop has a scenario of its own below. Without a wakes object the
  // verifier reports UNKNOWN - correctly, and that would make the "consistent fixture" case red.
  const HEALTH_OK='{"ok":true,"worker":"alive","node_state":{"state":"idle"},"wakes":{"dispatchable":0,"due":0,"held_due":0,"known":true,"deploy_waiting":0,"first_tick_at":1795547600,"ticks_since_start":42,"ticking_for_s":84,"last_dispatch_at":1795547610.602,"last_tick":{"at":1795547610,"error":"","outcome":"ok"},"oldest_dispatchable_age_s":0,"published_age_ms":386}}';
  const HEALTH_RED='{"ok":true,"worker":"alive","node_state":{"state":"idle"},"wakes":{"dispatchable":1,"due":1,"held_due":0,"known":true,"deploy_waiting":0,"first_tick_at":1795547616,"ticks_since_start":3,"ticking_for_s":400,"last_dispatch_at":1795547610.9721,"last_tick":{"at":1795547620,"error":"no such column: run_id","outcome":"selfloop_tick_failed"},"oldest_dispatchable_age_s":200,"published_age_ms":1907}}';
  const mockHealth=(body)=>writeExec(path.join(mock,'curl'),`#!/usr/bin/env bash\necho '${body}'\n`);
  mockHealth(HEALTH_OK);
  writeExec(path.join(mock,'ss'),'#!/usr/bin/env bash\necho \'LISTEN 0 4096 127.0.0.1:8799 0.0.0.0:* users:(("wa",pid=1234,fd=3))\'\n');
  writeExec(path.join(mock,'powershell.exe'),'#!/usr/bin/env bash\necho 1234\n');


  const clean=verify();
  check(clean.status===0&&clean.result.failed===0&&clean.result.skipped===0,`consistent fixture passes without skips: ${JSON.stringify(clean.result.results)}`);
  check(clean.result.results.some(item=>item.name==='shipped skills == the install record'&&item.status==='ok'),'the skills this commit ships are compared to their installed copies');
  // A DEAD SELF-WAKE LOOP FAILS THE INSTALL, BY NAME (r8c item G). The node can answer 200 and say ok:true for
  // 2.5 hours while it dispatches nothing (measured 24/11); this is the line that refuses it, once per red.
  check(clean.result.results.some(item=>item.name==='the self-wake loop'&&item.status==='ok'),`a healthy node passes the self-wake rule: ${JSON.stringify(clean.result.results.filter(r=>r.name==='the self-wake loop'))}`);
  mockHealth(HEALTH_RED);
  const deadLoop=verify();
  const wakeRows=deadLoop.result.results.filter(r=>r.name==='the self-wake loop');
  check(deadLoop.status===1&&wakeRows.some(r=>r.status==='fail'&&/selfloop_tick_failed/.test(r.detail)),`a dead self-wake loop fails verification by name: ${JSON.stringify(wakeRows)}`);
  check(wakeRows.some(r=>r.status==='fail'&&/self_wake_stalled/.test(r.detail)),`and every red is its own row: ${JSON.stringify(wakeRows)}`);
  mockHealth(HEALTH_OK);
  check(clean.result.results.some(item=>item.name==='shipped skills == the install record'&&item.status==='ok'),'the skills are compared to their installed copies');

  for(const rel of ['scripts/codemode-build.mjs','scripts/check-embedded-runtime.lua']){
    const dest=path.join(install,rel);fs.appendFileSync(dest,'\nprivate installed drift\n');
    const changed=verify();
    check(changed.status===1&&changed.result.results.some(x=>x.name==='shipped '+rel+' == the install record'&&x.status==='fail'),'native shipping helper drift refuses exact verifier equality: '+rel);
    fs.copyFileSync(path.join(tree,rel),dest);
  }
  const measurement=path.join(install,'scripts/measure-sentinel-io.ps1');
  fs.rmSync(measurement);
  const missingMeasurement=verify();
  check(missingMeasurement.status===1&&missingMeasurement.result.results.some(x=>x.name==='shipped scripts/measure-sentinel-io.ps1 == the install record'&&x.status==='fail'),'missing shipped measurement fails rather than green installation');
  fs.copyFileSync(path.join(tree,'scripts/measure-sentinel-io.ps1'),measurement);

  for(const rel of shipped.filter(item=>item.includes('git-orchestrator'))){
    const dest=path.join(home,'.wasm-agent',rel);fs.appendFileSync(dest,'\ninstalled drift fixture\n');
  }
  const drift=verify();
  check(drift.status===1&&drift.result.failed===2&&drift.result.skipped===0,'both source drifts fail verification without masking other checks');
  const failedNames=drift.result.results.filter(item=>item.status==='fail').map(item=>item.name);
  check(failedNames.includes('shipped skills == the install record')&&failedNames.includes('the install is one commit'),'verdict names the drifted skills and that the install is no longer one commit');
  check(fs.readFileSync(path.join(home,'.wasm-agent','skills/git-orchestrator/SKILL.md'),'utf8').endsWith('installed drift fixture\n'),'verifier only observes the installed fixture and does not repair it');

  // An INTERIM record is the state a deploy that died after installing the node leaves behind: upgrade.sh
  // recorded the bytes it placed, the deploy that owns the record never wrote its exact-commit one. The
  // verdict must name that, not only report a commit it cannot resolve.
  fs.writeFileSync(path.join(install,'installed.txt'),
    finalRecord().replace('record_role=final','record_role=interim').replace('source_provenance=clean-built-by-deploy','source_provenance=unverified-binary').replace('commit='+installedCommit,'commit=unknown'));
  const interim=verify();
  const interimCheck=interim.result.results.find(item=>item.name==="the install record is its owner's final one");
  check(interim.status===1&&interimCheck?.status==='fail','an interim record fails verification');
  check(/did not reach its own record step/.test(interimCheck.detail),`the failure names the cause: ${interimCheck.detail}`);

  // F1 of the review of change/deploy-unbound: `record_role=final` says the deploy reached its record step,
  // NOT that it finished - the record is written early, on purpose. The deploy's own verdict
  // (deploy-result.json) is what says it finished, and nothing read it. Every state a death after the early
  // write can leave must be named by the verifier, and a matching verdict must pass.
  for(const rel of shipped.filter(item=>item.includes('git-orchestrator'))){fs.copyFileSync(path.join(tree,rel),path.join(home,'.wasm-agent',rel));}
  const verdictCases=[
    ['missing',()=>fs.rmSync(VERDICT,{force:true}),/does not exist/],
    ['stale',()=>fs.writeFileSync(VERDICT,verdict('2026-10-02T19:29:00Z',true,'an earlier deploy')),/OLDER than the record/],
    ['not ok',()=>fs.writeFileSync(VERDICT,verdict('2026-10-02T19:31:00Z',false,'upgrade.sh failed')),/ok=false/],
  ];
  for(const [label,mutate,expected] of verdictCases){
    fs.writeFileSync(path.join(install,'installed.txt'),finalRecord());
    mutate();
    const run=verify();
    const found=run.result.results.find(item=>item.name==="the deploy's verdict matches the record");
    check(found?.status==='fail',`a ${label} deploy verdict fails verification: ${JSON.stringify(found)}`);
    check(expected.test(found?.detail??''),`the ${label} case says which state it found: ${found?.detail}`);
  }
  fs.writeFileSync(path.join(install,'installed.txt'),finalRecord());
  fs.writeFileSync(VERDICT,verdict('2026-10-02T19:31:00Z',true,'installed the fixture node'));
  const consistent=verify();
  check(consistent.status===0&&consistent.result.failed===0,
    `a final record with a matching verdict passes: ${JSON.stringify(consistent.result.results.filter(item=>item.status!=='ok'))}`);
  check(consistent.result.results.find(item=>item.name==="the deploy's verdict matches the record")?.status==='ok',
    'the matching verdict is reported as ok, not skipped');

  // THE INSTALL VERIFIER DOES NOT DEPEND ON `ss` (lesson les-f74ed81fd1cd). `ss` is an optional utility - a slim
  // image ships no iproute2 - and the verifier read its absence as "nothing is listening" and reported a healthy
  // install as FAILED. Two facts, then the fixture that proves they are the ones being tested: a PATH without
  // `ss` leaves the verdict unchanged (the kernel's /proc answers), and a machine that has none of ss, netstat
  // and /proc says "not checked" - a skip, never a failure.
  if(process.platform!=='linux'){
    console.log('listener-probe scenarios skipped: /proc/net/tcp is a Linux answer');
  }else{
    // A *directory* named `ss` does not mask the real utility: bash skips it and finds the real one further
    // along the PATH (measured), so the PATH is one directory holding every tool this machine has except the
    // probes. Nothing else about the run changes.
    const binWithout=(deny)=>{
      const dir=path.join(root,'bin-without-'+deny.join('-'));
      if(fs.existsSync(dir)) return dir;
      fs.mkdirSync(dir,{recursive:true});
      for(const from of (process.env.PATH||'').split(path.delimiter)){
        if(!from) continue;
        let names=[];try{names=fs.readdirSync(from);}catch{continue;}
        for(const name of names){
          if(deny.includes(name)) continue;
          const to=path.join(dir,name);
          if(fs.existsSync(to)) continue;
          try{fs.symlinkSync(path.join(from,name),to);}catch{}
        }
      }
      return dir;
    };
    // The mocked /health (curl) is the one fixture program the probes must not hide.
    const mockNoProbe=path.join(root,'mock-no-probe');fs.mkdirSync(mockNoProbe,{recursive:true});
    fs.copyFileSync(path.join(mock,'curl'),path.join(mockNoProbe,'curl'));
    const noProbePath=`${mockNoProbe}${path.delimiter}${binWithout(['ss','netstat','lsof','fuser','powershell.exe'])}`;
    const probes=spawnSync('bash',['-c','command -v ss netstat lsof powershell.exe'],{env:{...process.env,PATH:noProbePath},encoding:'utf8'});
    check(probes.status!==0&&probes.stdout.trim()==='',`the fixture PATH carries none of the listener probes: ${probes.stdout}`);

    const noSs=verify({PATH:noProbePath});
    const noSsRows=noSs.result.results.filter(item=>item.name.startsWith('the pid on :') && item.name.endsWith(' is the node'));
    check(noSs.status===0&&noSs.result.failed===0&&noSs.result.skipped===0,
      `a PATH without ss leaves the verdict unchanged: ${JSON.stringify(noSs.result.results.filter(item=>item.status!=='ok'))}`);
    check(noSsRows.length===1&&noSsRows[0].status==='ok'&&/asked via proc/.test(noSsRows[0].detail),
      `the listener is named from /proc when ss is absent: ${JSON.stringify(noSsRows)}`);

    // A machine with none of the three cannot be asked at all, and that is not the install's failure.
    const noProbeRoot=path.join(root,'proc-no-probe');fs.mkdirSync(noProbeRoot,{recursive:true});
    const unasked=verify({PATH:noProbePath,WA_PROC_ROOT:noProbeRoot});
    const unaskedRows=unasked.result.results.filter(item=>item.name.startsWith('the pid on :') && item.name.endsWith(' is the node'));
    check(unasked.status===0&&unasked.result.failed===0,
      `a machine that cannot be asked is not a failed install: ${JSON.stringify(unasked.result.results.filter(item=>item.status==='fail'))}`);
    check(unaskedRows.length===1&&unaskedRows[0].status==='skip'&&/not checked/.test(unaskedRows[0].detail),
      `an unnameable listener is "not checked", not FAIL: ${JSON.stringify(unaskedRows)}`);
  }
  console.log(`verify install checks ok (${checks} checks, 0 skipped; isolated source/install fixture)`);
} finally {
  assert.equal(path.dirname(path.resolve(root)),path.resolve(os.tmpdir()));
  fs.rmSync(root,{recursive:true,force:true});
}
