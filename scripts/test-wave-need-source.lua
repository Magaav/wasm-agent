-- CLOSURES NEVER REQUEST AN INSTALL (Fable 30/11, option D item 3). A wave end that changed the install records
-- the source it needs and reads "landed, waiting for a proven build <sha>"; the obligation is satisfied when the
-- installed commit CONTAINS that source. Nothing is written to the sentinel's box, nothing is reserved, and
-- admissions stay open. Real git fixture, private install dir; no sentinel, no provider.
local json=dofile('lua/vendor/json.lua')
local memory=dofile('lua/core/memory.lua');memory.setup()
local checks=0;local function check(v,label) assert(v,label);checks=checks+1;print('  ok   '..label) end
local function sh(cmd) local r=json.decode(host.exec(cmd,'.',60));assert(r.code==0,cmd..': '..json.encode(r));return (r.stdout or ''):gsub('%s+$','') end
local q=function(s) return "'"..tostring(s):gsub("'","'\\''").."'" end
local W=sh('mktemp -d')
local main=W..'/main';local remote=W..'/remote.git';local install=W..'/install';local box=W..'/box/requests'
sh('git init -q --bare '..q(remote)..' && git init -q -b main '..q(main)..' && mkdir -p '..q(install)..' '..q(box))
local function commit(msg) sh('cd '..q(main)..' && git -c user.name=t -c user.email=t@e commit -q --allow-empty -m '..q(msg)) return sh('git -C '..q(main)..' rev-parse HEAD') end
local a=commit('one');local b=commit('two')
sh('git -C '..q(main)..' remote add origin '..q(remote)..' && git -C '..q(main)..' push -q origin main')
local function installed(sha) assert(host.write_file(install..'/installed.txt','commit='..sha..'\n')) end
local wd=dofile('lua/core/wave_deploy.lua')

print('test-wave-need-source: the wave end asks nothing of the sentinel')
installed(a)
local out=wd.ensure({active=0,install=install,main=main,requests=box,state={},now=host.now()})
check(out.state=='waiting_proven' and out.needs==b,'behind main: waiting for a proven build of origin/main')
check(out.line=='deploy: landed, waiting for a proven build '..b:sub(1,8),'the line says so: '..tostring(out.line))
check(#json.decode(host.list_dir(box)).entries==0,'no request file was written')
check(wd.write==nil,'there is no request writer left to call')
installed(b)
check(wd.ensure({active=0,install=install,main=main,requests=box}).state=='not_needed','installed == main: not needed')
check(wd.ensure({active=2,install=install,main=main}).state=='skipped','an active wave decides nothing')

print('test-wave-need-source: the need is satisfied by ancestry')
local wave=dofile('lua/core/wave_autoflush.lua')
check(wave.contains(main,a,b),'a later installed commit contains the needed source')
check(not wave.contains(main,b,a),'an earlier one does not')
check(not wave.contains(main,a,nil) and not wave.contains(main,a,''),'an unknown installed commit contains nothing')
local s={children={c1={fingerprint='f1'},c2={fingerprint='f2'}},requests={},generation={id='g'},
  needs={id='n',state='waiting_proven',source={sha=b},fingerprints={c1='f1',c2='old'}}}
check(wave.satisfy(s,{main=main},a)==nil and s.needs~=nil,'installed behind the need: still waiting, nothing covered')
check(s.children.c1.covered==nil,'...no child is covered yet')
local done=wave.satisfy(s,{main=main},b)
check(done and s.needs==nil and s.obligation=='installed_verified','installed contains it: satisfied')
check(s.children.c1.covered=='f1' and s.children.c2.covered==nil,'only the fingerprints the need recorded are covered')
check(s.generation.closed and s.requests[1].installed==b,'the generation closes and the satisfied need is kept as history')
check(wave.waiting_line(b)=='landed, waiting for a proven build '..b:sub(1,12),'status wording')

print('test-wave-need-source: the closure path has no request left in it')
local src=assert(host.read_file('lua/core/wave_autoflush.lua'))
check(not src:find('request_bound(',1,true),'wave_autoflush never calls update.request_bound')
check(not src:find('s%.inflight=[^n]'),'and never reserves (no new inflight; old ones still read through observe)')
local dsrc=assert(host.read_file('lua/core/wave_deploy.lua'))
check(not dsrc:find('host.write_file',1,true),'wave_deploy writes no file at all')
sh('rm -rf '..q(W))
print('test-wave-need-source: '..checks..' checks, 0 failed')
