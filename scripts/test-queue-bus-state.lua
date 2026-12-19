-- The three host providers of p2c, end to end, in one running service component:
--   * `wa:queue` (docs/QUEUE.md)  — produce -> consume -> done, dedupe, a progress stream, the admin
--     surface, and a queue name outside the manifest grant refused;
--   * `wa:bus` (docs/BUS.md)      — publish -> subscribe on the component's own topic, `source` set
--     by the host, and a topic outside the namespace refused;
--   * versioned state (docs/STATE.md) — a v1 namespace, then a manifest that declares
--     `state_version: 2`, migrated on a snapshot copy and swapped in before the guest starts; and a
--     version with no step in the host's registry refused with the old state intact.
--
-- Needs the fixture installed (`scripts/build-components.sh svc-queue-echo`, which scripts/test.sh
-- does into its own component directory). Without it this says so and returns: a skip is reported as
-- a skip, never as a pass.
local json=dofile('lua/vendor/json.lua')
local checks=0
local function check(value,label)checks=checks+1;if not value then error('QUEUE/BUS/STATE CHECK FAILED: '..label)end end
local function text(value)return tostring(value or '')end

local name='svc-queue-echo'
local dir=host.getenv('WA_COMPONENTS_DIR') or ''
local fixture
for _,component in ipairs(json.decode(host.components()) or {})do
  if component.name==name then fixture=component end
end
if not fixture then
  print('queue, bus and state checks: fixture not installed (runtime checks skipped)')
  return
end
assert(fixture.ok and fixture.sha256,name..': '..text(fixture.error))
assert(host.service and host.state and dir~='',name..': missing service/state host or component directory')

local function call(request)return json.decode(host.service(json.encode(request)))end
local function state_status()return json.decode(host.state(json.encode({action='status',name=name})))end
local function stop()return call({action='stop',name=name})end
local function logs()
  local reply=call({action='logs',name=name,bytes=1<<20})
  assert(reply.ok and reply.log,name..': '..text(reply.error))
  return reply.log,reply.bytes or 0
end

-- The log survives stop/start. The guest emits its first heartbeat only AFTER state, queue and bus
-- probes. Wait for that boundary, not a fixed delay or the previous install's migration message.
local function start(attempt)
  local _,offset=logs()
  local reply=call({action='start',name=name,config={tick_ms=100,attempt=attempt}})
  if not reply.ok then return reply end
  assert(reply.started and reply.sha256==fixture.sha256,'unexpected instance: '..json.encode(reply))
  local deadline=host.monotonic_ms()+5000
  repeat
    local log,size=logs()
    if size<offset then offset=0 end -- rotated at start
    local fresh=log:sub(math.max(1,#log-(size-offset)+1))
    if fresh:find('heartbeat\n',1,true) then return reply,fresh end
    assert(host.monotonic_ms()<deadline,'no new heartbeat: '..fresh)
    host.sleep('50')
  until false
end
local function manifest_path()return dir..'/'..name..'.json' end
local function write_state_version(version)
  local manifest=host.read_file(manifest_path())
  check(manifest~=nil,'the installed manifest is readable')
  local rewritten,n=manifest:gsub('"state_version"%s*:%s*%d+','"state_version": '..tostring(version))
  check(n==1,'the manifest declares a state_version to rewrite')
  assert(host.write_file(manifest_path(),rewritten),'cannot update fixture manifest')
end

-- 1. A v1 install: an empty namespace starts at the version the component declares, and the guest
--    writes the v1 shape of its own note.
local first,log1=start(true)
check(first.ok,'the v1 install started: '..json.encode(first))
check(first.state and first.state.state=='fresh' and first.state.schema==1,'a fresh namespace at the declared version 1: '..json.encode(first.state))
check(first.sha256==fixture.sha256,'the pin is reported back')
-- Match complete values, not prefixes like chunks=10 or an unrelated refusal.
for _,fact in ipairs({
  'state v1 fresh (wrote note)\n',
  'queue ok job=', ' deduped=true ', ' chunks=1 ', ' state=State::Done\n',
  'queue stats ready=0 done=1 ',
  'bus ok ', 'matched=1 delivered=1 ', ' source='..name..' ', ' payload=hello\n',
  'bus done delivered=0\n',
  'queue refused queue_namespace_not_granted:producer\n',
  'bus refused Error::Refused("bus_subscribe_denied:'..name..':other.thing")\n',
})do
  check(log1:find(fact,1,true)~=nil,'missing '..fact..' in '..log1)
end
check(log1:find('refusal missing',1,true)==nil,'no refusal is missing where one is expected: '..log1)

-- 2. The upgrade: the same module, a manifest that declares state_version 2. The host snapshots the
--    namespace, migrates a copy, and only then swaps it in; the guest therefore starts on v2 data.
check(stop().was_running==true,'the v1 instance stopped')
write_state_version(2)
local second,log2=start(false)
check(second.ok,'the v2 install started: '..json.encode(second))
check(second.state and second.state.state=='migrated','the install migrated rather than restarted: '..json.encode(second.state))
check(second.state and second.state.from==1 and second.state.to==2,'the migration went 1 -> 2: '..json.encode(second.state))
check(second.state and text(second.state.snapshot)~='','the pre-migration snapshot was kept: '..json.encode(second.state))
check(log2:find('state v2 migrated value=written at v1',1,true)~=nil,'the guest reads the migrated shape with the old value: '..log2)
check(log2:find('state v2 stale',1,true)==nil,'the v1 key did not survive the migration: '..log2)
local status=state_status()
check(status.ok and status.schema==2,'the namespace reports schema 2: '..json.encode(status))
check(status.snapshots and status.snapshots>=1,'the snapshot directory has a backup: '..json.encode(status))

-- 3. A version this host has no step for is refused, and refusing must not touch the state: that is
--    the "transactional" half of the install, and the only half a person can see from outside.
check(stop().was_running==true,'the v2 instance stopped')
write_state_version(3)
local third=start(false)
check(third.ok==false,'an install with no step path is refused')
check(text(third.error):find('state_no_migration_path',1,true)~=nil,'the refusal names the missing step: '..json.encode(third))
local after=state_status()
check(after.ok and after.schema==2,'the refused install left the state at schema 2: '..json.encode(after))
local live=call({action='status',name=name})
check(live.state=='not_running','a refused install starts nothing: '..json.encode(live))

-- 4. Back to the version the state is at: no work, and the guest still reads v2 data.
write_state_version(2)
local fourth,log4=start(false)
check(fourth.ok,'the restored manifest starts: '..json.encode(fourth))
check(fourth.state and fourth.state.state=='up-to-date','a namespace already at the version is up to date: '..json.encode(fourth.state))
check(log4:find('state v2 migrated value=written at v1',1,true)~=nil,'the guest still reads the migrated shape: '..log4)
check(stop().was_running==true,'the final instance stopped')

print('queue, bus and state checks: '..checks)
