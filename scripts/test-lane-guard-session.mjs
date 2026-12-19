// A WORKER CANNOT NAME ITS PARENT'S SESSION (14/12, review of factory-boring item 10).
//
// Item 10 made the operations supervisor export WA_OPERATION_SESSION, and its first version of
// scripts/lib/lane-guard.mjs callerSession trusted that variable before the process lineage. Any process can set an
// environment variable, so a worker could have named its top-level parent's session and landed as it - the thing the
// lane refuses a worker. This row pins the rule: the lineage is the authority, the variable only fills its gap, and a
// subagent task's variable is never believed.
import {callerSession} from './lib/lane-guard.mjs';

let checks = 0;
const ok = (cond, what) => { if (!cond) { console.error('FAIL ' + what); process.exit(1); } checks += 1; };

// A lineage that answers 'parent-real' (one supervisor above, one operation naming that session).
const sup = {pid: 900, base: 'wa-operations-supervisor'};
const shell = {pid: 901, base: 'bash'};
const lineageWith = (session) => ({
  lineage: () => [shell, sup], self: 902, start: () => 100,
  operations: () => [{at: 99.9, name: 'op-1', file: 'op-1'}], sessionOf: () => session,
});
const noLineage = {lineage: () => []};

// 1. no variable: the lineage answers
ok(callerSession({...lineageWith('parent-real'), env: {}}).session === 'parent-real', 'no variable: the lineage answers');
// 2. the variable agrees with the lineage: accepted
ok(callerSession({...lineageWith('parent-real'), env: {WA_OPERATION_SESSION: 'parent-real'}}).session === 'parent-real',
  'agreeing variable: accepted');
// 3. the variable disagrees with the lineage: refused (null session, named why)
const spoof = callerSession({...lineageWith('child-own'), env: {WA_OPERATION_SESSION: 'parent-real'}});
ok(spoof.session === null && /lineage says child-own/.test(spoof.why), 'disagreeing variable: refused by name');
// 4. no lineage, not spawned work: the variable fills the gap
ok(callerSession({...noLineage, env: {WA_OPERATION_SESSION: 'top-1'}}).session === 'top-1', 'no lineage, top-level: the variable fills the gap');
// 5. no lineage, a subagent task: the variable is never believed
const child = callerSession({...noLineage, env: {WA_OPERATION_SESSION: 'parent-real', WASM_AGENT_PROVENANCE: 'child'}});
ok(child.session === null && /not believed/.test(child.why), 'subagent task: its variable is never believed');

console.log(`lane guard session: ${checks} checks ok`);
