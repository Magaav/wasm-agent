// The gate lane's contract, tested with real processes: a real queue, a real kill, a real
// OS-held lease. The gate itself is never run here - a fake command stands in for it, because
// what is under test is *when* a command runs, not what it is.
//
// Each check exists for a way the lane could lie:
//   * two requests together: exactly one holds a slot, and the other's recorded reason names
//     the holder, its elapsed time and the depth it is waiting at (no silent "queued");
//   * order: the earlier request runs first, and a later one cannot overtake it by polling
//     luckily;
//   * the holder is killed mid-run: the slot is NOT handed on while the gate it started is
//     still alive (`orphaned`), and when that process is gone the claim is `abandoned` with
//     both pids in the record and the next request runs - recovery by proof of death, never
//     by a timeout;
//   * a request that cannot be satisfied ends `refused` with the reason it gave up on, and
//     does not run later, on any tick;
//   * `acquire`/`release` lets a caller keep its own runner, and a live lease is never
//     reconciled by anyone else;
//   * a killed `acquire` caller whose own gate survives it does NOT free the slot: the lane names
//     the process the dead holder started, refuses to reconcile that row while it runs, and frees
//     the slot - by the watchdog or by `reconcile --evidence` - only once it is gone (its own
//     suite below, so the 30 checks above stay the record they were);
//   * an exit 0 with no gate verdict line is recorded as un-verdicted, never as a pass.
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const assert = require('node:assert/strict');
const {spawn, spawnSync} = require('node:child_process');

const repo = path.resolve(__dirname, '..');
const lane = path.join(repo, 'scripts', 'gate-lane.mjs');
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-gate-lane-'));
const state = path.join(root, 'lane');
const longGate = ['node', '-e', 'setTimeout(()=>{},60000)'];
const skippedGate = ['node', '-e', "process.stdout.write('smoke ok (2 skipped)\\n')"];
const silentGate = ['node', '-e', "process.stdout.write('nothing was tested\\n')"];
const children = new Set();
// Processes the lane does not own and the test must still not leave behind: the detached gates the
// acquire mode scenario starts, plus their acquirers.
const strays = new Set();
let checks = 0;
const check = (value, label) => { assert.ok(value, label); checks += 1; };
// The acquire-mode orphan suite counts itself, so the line above stays "30 checks" whatever this
// section grows to: the pair's numbers are each other's evidence.
let orphanChecks = 0;
const checkO = (value, label) => { assert.ok(value, label); orphanChecks += 1; };
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
function cli(args, {env = {}, detached = false} = {}) {
  const child = spawn(process.execPath, [lane, ...args], {
    cwd: repo, detached, windowsHide: true,
    env: {...process.env, ...env, WA_GATE_LANE_DIR: state},
    stdio: ['ignore', 'pipe', 'pipe']});
  children.add(child);
  const result = {child, pid: child.pid, stdout: '', stderr: '', code: null};
  child.stdout.on('data', chunk => { result.stdout += chunk; });
  child.stderr.on('data', chunk => { result.stderr += chunk; });
  result.done = new Promise(resolve => child.on('close', code => { result.code = code; children.delete(child); resolve(result); }));
  return result;
}
const laneSync = args => {
  const result = spawnSync(process.execPath, [lane, ...args], {cwd: repo, encoding: 'utf8',
    windowsHide: true, env: {...process.env, WA_GATE_LANE_DIR: state}, timeout: 60000});
  assert.ifError(result.error);
  return {code: result.status, stdout: String(result.stdout), stderr: String(result.stderr)};
};
function status() {
  const result = laneSync(['status', '--json']);
  assert.equal(result.code, 0, result.stderr);
  return JSON.parse(result.stdout);
}
const receipt = text => JSON.parse(text.slice(text.indexOf('{')));
const entryOf = (snapshot, id) =>
  [...snapshot.held, ...snapshot.queue, ...snapshot.recent].find(entry => entry.id === id);
async function until(operation, label, ms = 30000) {
  const deadline = Date.now() + ms;
  let last = null;
  while (Date.now() < deadline) {
    last = await operation();
    if (last) return last;
    await sleep(150);
  }
  throw Error(`timed out waiting for ${label}; last state: ${JSON.stringify(status(), null, 1)}`);
}
const pidAlive = pid => {
  try { process.kill(pid, 0); return true; } catch (error) { return error.code === 'EPERM'; }
};
function killTree(pid) {
  if (process.platform === 'win32') spawnSync('taskkill', ['/F', '/T', '/PID', String(pid)], {windowsHide: true});
  else {
    // The holder is not a group leader (spawned without `detached`), so `-pid` named no group and only the
    // holder died: its gate lived on as `orphaned` and the waiter never ran (Linux, 30/10). Descendants
    // first, read from ps, then the process itself - what `taskkill /T` does.
    const kids = (spawnSync('ps', ['-o', 'pid=', '--ppid', String(pid)], {encoding: 'utf8'}).stdout || '')
      .split(/\s+/).filter(Boolean).map(Number);
    for (const kid of kids) killTree(kid);
    try { process.kill(-pid, 'SIGKILL'); } catch { try { process.kill(pid, 'SIGKILL'); } catch {} }
  }
}
// The kill the reported defect is about: one process, no tree (no `/T`).
const killOne = pid => (process.platform === 'win32'
  ? spawnSync('taskkill', ['/F', '/PID', String(pid)], {windowsHide: true})
  : (() => { try { process.kill(pid, 'SIGKILL'); } catch {} return null; })());

async function main() {
  // 1. A single request runs, and its own words are the record.
  const alone = cli(['run', '--label', 'alone', '--json', '--sample-seconds', '1', '--poll-ms', '300',
    '--', ...['node', '-e', "const t=Date.now();while(Date.now()-t<2500){};process.stdout.write('smoke ok (2 skipped)\\n')"]]);
  const aloneResult = await alone.done;
  check(aloneResult.code === 0, `a lone request must run and exit 0: ${aloneResult.stderr}`);
  const aloneReceipt = receipt(aloneResult.stdout);
  const fast=await cli(['run','--label','fast-sampled','--sample-seconds','1','--json','--',
    process.execPath,'-e',"console.log('smoke ok (0 skipped)')"]).done;
  check(fast.code===0 && receipt(fast.stdout).verdict_found,
    'a command exiting before sampler startup is still observed and settled');
  check(aloneReceipt.state === 'done' && aloneReceipt.obtained === true, 'the lone request is recorded as done');
  check(aloneReceipt.skipped === 2 && aloneReceipt.verdict_found === true,
    'the skip count comes from the gate\'s own verdict line');
  check(aloneReceipt.gate_ms >= 2000, 'the gate duration is the command\'s, not the lane\'s');
  check(aloneReceipt.cpu?.available === true && aloneReceipt.cpu.samples >= 1
    && aloneReceipt.cpu.peak_processes_in_tree >= 1,
  `CPU must be sampled from the command's own process tree: ${JSON.stringify(aloneReceipt.cpu)}`);

  // 2. Two together: one runs, one waits with a recorded reason naming the holder.
  const holder = cli(['run', '--label', 'pair-holder', '--sample-seconds', '0', '--poll-ms', '400', '--', ...longGate]);
  await until(async () => status().held.some(entry => entry.label === 'pair-holder'),
    'the first of the pair to be running');
  const waiting = cli(['run', '--label', 'pair-waiter', '--json', '--sample-seconds', '0', '--poll-ms', '400',
    '--wait-seconds', '900', '--', ...skippedGate]);
  const pair = await until(async () => {
    const snapshot = status();
    const entry = snapshot.queue[0];
    return entry?.state === 'waiting' && entry.reason?.includes('capacity 1 of 1') ? snapshot : null;
  }, 'the second request to record why it waits');
  const [blocked] = pair.queue;
  const [holderEntry] = pair.held;
  check(blocked.waits_for === holderEntry.id,
    'the waiting record names the slot it waits behind');
  check(blocked.reason.includes(`#${holderEntry.id}`) && blocked.reason.includes('queue depth 1'),
    `the reason names the holder and the depth: ${blocked.reason}`);
  check(blocked.depth === 1 && pair.queue.length === 1 && pair.held.length === 1, 'exactly one request waits, at depth 1');
  await sleep(1200); // a wait that is long enough to be a wait.
  killTree(holder.pid);
  const holderDone = await holder.done;
  laneSync(['reconcile','--id',String(holderEntry.id),'--evidence','owned fixture process tree stopped with killTree and owner exit observed']);
  const waitingResult = await until(async () => (waiting.code === null ? null : waiting), 'the waiter to finish');
  check(holderDone.code === null || holderDone.code !== 0, 'the killed holder does not report a gate pass');
  check(waitingResult.code === 0, `the waiter runs after the slot frees: ${waitingResult.stderr}`);
  const queuedReceipt = receipt(waitingResult.stdout);
  check(queuedReceipt.waited_ms >= 1000 && queuedReceipt.verdict_found === true,
    `the waiter records the wait and then the gate's own verdict: ${queuedReceipt.waited_ms} ms waited`);
  const afterPair = status();
  check(afterPair.slots_held === 0 && afterPair.waiting === 0, 'the lane is empty again after both settle');

  // 3. Kill the holder mid-run. Two outcomes are possible and both are the lane's contract:
  //    the gate outlives its holder (Linux, or a kill that takes only the parent) so the slot
  //    stays held as `orphaned` until that process is gone; or the gate dies with its holder
  //    (measured on Windows). Either way, explicit owner drain evidence is required.
  const doomed = cli(['run', '--label', 'doomed-holder', '--sample-seconds', '0', '--poll-ms', '400', '--', ...longGate]);
  const doomedEntry = await until(async () => {
    const entry = status().held.find(item => item.label === 'doomed-holder');
    return entry && entry.gate_pid ? entry : null;
  }, 'the doomed holder to start a gate');
  const survivor = cli(['run', '--label', 'after-death', '--sample-seconds', '0', '--poll-ms', '400', '--', ...skippedGate]);
  await until(async () => status().queue.some(entry => entry.label === 'after-death'), 'the survivor to queue');
  process.kill(doomed.pid, 'SIGKILL');
  await sleep(400);
  const gateSurvived = pidAlive(doomedEntry.gate_pid);
  const settled = await until(async () => {
    const entry = status().held.find(item => item.label === 'doomed-holder')
      || status().recent.find(item => item.label === 'doomed-holder');
    return entry && /^(orphaned|abandoned)$/.test(entry.state) ? entry : null;
  }, 'the killed holder to be settled by proof of death');
  console.log(`note: killing holder pid ${doomed.pid} left its gate pid ${doomedEntry.gate_pid}`
    + ` ${gateSurvived ? 'ALIVE, so the slot stays held' : 'gone; explicit owner drain evidence still required'}`
    + ` (${process.platform})`);
  check(settled.state === 'orphaned',
    `the recorded state follows the gate's real liveness: ${settled.state}`);
  check(settled.reason.includes(`pid ${doomed.pid}`) && settled.reason.includes(`pid ${doomedEntry.gate_pid}`)
    && /gone|died|no longer observed/.test(settled.reason),
  `the record names the dead holder and the gate it started: ${settled.reason}`);
  if (gateSurvived) {
    check(status().queue.length === 1 && survivor.code === null,
      'the next request is still waiting, because the cores are still busy');
    const refusedReconcile = laneSync(['reconcile', '--id', String(settled.id), '--evidence', 'I looked at it']);
    check(refusedReconcile.code === 1 && /still burning cores/.test(refusedReconcile.stderr),
      'a reconcile is refused while the recorded gate process is alive');
    process.kill(settled.gate_pid, 'SIGKILL');
  } else {
    check(status().slots_held === 1, 'dead roots retain uncertain descendant ownership');
  }
  laneSync(['reconcile','--id',String(settled.id),'--evidence','owned fixture gate and holder stopped; single-process fixture descendants observed absent']);
  const survivorResult = await until(async () => (survivor.code === null ? null : survivor), 'the survivor to run');
  check(survivorResult.code === 0, `the next request runs once the slot is free: ${survivorResult.stderr}`);
  const abandoned = status().recent.find(entry => entry.id === settled.id);
  check(abandoned.state === 'abandoned' && abandoned.reason.includes('reconciled'),
    `the abandoned claim is reconcilable after the death: ${abandoned.reason}`);

  // 4. A request that can never be satisfied ends visibly, and never runs later.
  const stuck = cli(['run', '--label', 'stuck-holder', '--sample-seconds', '0', '--poll-ms', '400', '--', ...longGate]);
  await until(async () => status().held.some(entry => entry.label === 'stuck-holder'), 'the stuck holder to run');
  const hopeless = cli(['run', '--label', 'hopeless', '--sample-seconds', '0', '--poll-ms', '400',
    '--wait-seconds', '3', '--', ...skippedGate]);
  const hopelessResult = await hopeless.done;
  check(hopelessResult.code === 75, `a request with no slot in reach exits 75, not a gate code: ${hopelessResult.code}`);
  const refusal = status();
  const hopelessRow = refusal.recent.find(entry => entry.label === 'hopeless');
  check(hopelessRow.state === 'refused' && /refused after holding no slot/.test(hopelessRow.reason)
    && hopelessRow.waits_for === refusal.held[0].id,
  `the refusal names the holder it gave up behind: ${hopelessRow.reason}`);
  check(/terminal, not a retry/.test(hopelessResult.stderr), 'the refusal says it is terminal');
  const noWait = cli(['run', '--label', 'no-wait', '--no-wait', '--sample-seconds', '0', '--', ...skippedGate]);
  const noWaitResult = await noWait.done;
  check(noWaitResult.code === 75 && /refused without waiting/.test(status().recent.find(entry => entry.label === 'no-wait').reason),
    '--no-wait refuses immediately with its reason recorded');
  killTree(stuck.pid);
  await stuck.done;
  const stoppedEntry=status().held.find(r=>r.label==='stuck-holder');
  if(stoppedEntry) laneSync(['reconcile','--id',String(stoppedEntry.id),'--evidence','owned stuck fixture process tree stopped and owner exit observed']);
  await sleep(1200);
  const afterRefusals = status();
  check(!afterRefusals.recent.some(entry => entry.label === 'hopeless' && /running|done/.test(entry.state)),
    'a refused request is never run on a later tick');

  // 5. acquire/release: the caller keeps its own runner. The acquirer blocks while it holds,
  //    because its own lease is the claim's proof of life, and it spawns nothing.
  const owner = cli(['acquire', '--label', 'owner-keeps-its-runner', '--holder-pid', String(process.pid)]);
  const acquired = await until(async () => (owner.stdout.includes('{') ? receipt(owner.stdout) : null),
    'the owner to be granted the slot');
  check(acquired.obtained === true && acquired.mode === 'acquire' && acquired.state === 'running'
    && acquired.command.includes('caller runs its own gate'),
  'acquire grants the slot and says it runs nothing');
  check(owner.code === null, 'the acquirer holds the slot by staying alive, not by exiting');
  const second = laneSync(['acquire', '--label', 'second-owner', '--no-wait', '--holder-pid', String(process.pid)]);
  check(second.code === 75 && /refused/.test(second.stderr),
    'a second acquire is refused while the first holds the slot');
  const liveReconcile = laneSync(['reconcile', '--id', String(acquired.id), '--evidence', 'looks idle to me']);
  check(liveReconcile.code === 1 && /A live owner is never reconciled/.test(liveReconcile.stderr),
    'a live lease refuses reconciliation by someone else');
  const released = laneSync(['release', '--id', String(acquired.id), '--exit', '0',
    '--detail', 'the holder ran its own gate']);
  check(released.code === 0 && status().held.length === 0, 'release frees the slot for the next request');
  const ownerExit = await until(async () => (owner.code === null ? null : owner), 'the acquirer to stop holding');
  check(ownerExit.code === 0, 'the acquirer exits once its slot is released');

  // 6. Exit 0 with no verdict line is un-verdicted, not a pass.
  const silentRun = cli(['run', '--label', 'no-verdict', '--json', '--sample-seconds', '0', '--', ...silentGate]);
  const silentResult = await silentRun.done;
  const silentReceipt = receipt(silentResult.stdout);
  check(silentResult.code === 0 && silentReceipt.verdict_found === false && silentReceipt.skipped === 0,
    'an exit 0 without the gate verdict is recorded as un-verdicted');
  check(/no gate verdict line/.test(silentResult.stderr),
    'and it says so on stderr rather than passing quietly');

  // 7. The `acquire` mode hole, closed with real processes. A caller takes a slot, spawns its own
  //    gate, and is killed while that gate survives it - the asymmetry this lane is not allowed to
  //    get wrong (`acquire` records no gate pid: the caller runs its gate *after* the grant, so the
  //    row cannot name it). The slot must NOT be free while a process the dead holder started for
  //    it is alive; the row must name what it is holding the slot for; and the documented
  //    reconcile path must settle it once that process is gone, even for a quiet caller.
  //
  //    This node's runtime reaps a *non-detached* child together with its parent (measured with a
  //    probe before this test was written), so the consumer starts its gate detached - that is what
  //    reproduces "a kill does not take the gate". Which of the two this machine does is read from
  //    the machine, not assumed, exactly as section 3 does.
  const consumerScript = path.join(root, 'acquire-consumer.cjs');
  fs.writeFileSync(consumerScript, `
const {spawn} = require('node:child_process');
const acquirer = spawn(process.execPath, [process.env.LANE, 'acquire', '--label', process.env.LABEL,
  '--holder-pid', String(process.pid), '--poll-ms', '300', '--wait-seconds', '60'],
  {stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true, detached: true, env: process.env});
let out = '';
acquirer.stdout.on('data', chunk => {
  out += chunk;
  const start = out.indexOf('{');
  if (start < 0) return;
  let grant; try { grant = JSON.parse(out.slice(start)); } catch { return; }
  const gate = process.env.GATE === 'none' ? null
    : spawn(process.execPath, ['-e', 'const t=Date.now();while(Date.now()-t<600000){}'],
      {stdio: 'ignore', windowsHide: true, detached: true});
  console.log(JSON.stringify({acquirer: acquirer.pid, grant: grant.id, gate: gate ? gate.pid : null}));
});
acquirer.stderr.on('data', chunk => process.stderr.write(chunk));
setTimeout(() => {}, 600000);
`);
  async function caller(label, gate = 'cpu') {
    const child = spawn(process.execPath, [consumerScript], {cwd: repo, windowsHide: true,
      stdio: ['ignore', 'pipe', 'pipe'],
      env: {...process.env, WA_GATE_LANE_DIR: state, LANE: lane, LABEL: label, GATE: gate}});
    children.add(child);
    let out = '', err = '';
    child.stdout.on('data', chunk => { out += chunk; });
    child.stderr.on('data', chunk => { err += chunk; });
    const deadline = Date.now() + 30000;
    while (Date.now() < deadline) {
      const open = out.indexOf('{');
      if (open >= 0) {
        try {
          const record = {child, label, ...JSON.parse(out.slice(open))};
          child.on('close', () => children.delete(child));
          if (record.gate) strays.add(record.gate);
          strays.add(record.acquirer);
          return record;
        } catch { /* the receipt is still arriving */ }
      }
      await sleep(150);
    }
    throw Error(`caller ${label} never got a slot: ${out} ${err}`);
  }
  // On POSIX the parent link disappears at death. Observe the detached gate while the
  // caller is alive, so the fresh reconciler has evidence even without its watchdog.
  function heldBy({child, label, grant, gate, acquirer}) {
    const snapshot = status();
    const row = entryOf(snapshot, grant);
    assert.ok(row?.mode === 'acquire' && row.label === label && row.state === 'running'
      && row.holder === child.pid && row.pid === acquirer && snapshot.slots_held === 1
      && pidAlive(acquirer) && pidAlive(gate), 'live caller, watchdog and gate for ' + label);
    if (process.platform !== 'win32') {
      assert.ok(JSON.parse(row.observed || '[]').some(item => item.pid === gate), 'gate recorded before kill');
    }
    return row;
  }
  async function stopCaller({child}) {
    assert.ok(child.kill('SIGKILL'), 'signal only the live caller');
    await until(() => child.signalCode !== null || child.exitCode !== null, 'the caller to exit');
  }
  async function stopDetached(pid) {
    assert.ok(strays.has(pid) && pidAlive(pid), 'only stop a live fixture process');
    killOne(pid);
    await until(() => !pidAlive(pid), `fixture pid ${pid} to exit`);
    strays.delete(pid);
  }

  const victim = await caller('acquire-victim');
  checkO(Number.isInteger(victim.grant) && Number.isInteger(victim.gate) && Number.isInteger(victim.acquirer),
    'the caller took a slot through acquire and started a gate of its own');
  const victimHeld = heldBy(victim);
  checkO(victimHeld.state === 'running',
    `the slot is held before the kill: ${victimHeld.state}`);
  checkO(victimHeld.gate_pid == null,
    'acquire records no gate pid, which is the hole this suite is about');
  await stopCaller(victim);
  const victimGateSurvived = pidAlive(victim.gate);
  const settledVictim = await until(async () => {
    const snapshot = status();
    const entry = entryOf(snapshot, victim.grant);
    return entry && /^(orphaned|abandoned)$/.test(entry.state) ? {snapshot, entry} : null;
  }, 'the killed caller\'s row to be settled by proof of death');
  console.log(`note: killing the acquire caller pid ${victim.child.pid} left its own gate pid`
    + ` ${victim.gate} ${victimGateSurvived ? 'ALIVE, so the slot stays held' : 'gone; drain evidence still required'}`
    + ` (${process.platform})`);
  //  The property first, then the row's words: a guard-removed run has to fail on the property
  //  (a free slot beside a live gate), not on one of the sentences that describe it.
  if (victimGateSurvived) {
    checkO(settledVictim.snapshot.slots_held === 1,
      'the slot is NOT free while the gate the killed caller started still runs');
    checkO(settledVictim.entry.state === 'orphaned',
      `the row follows the gate's real liveness: ${settledVictim.entry.state}`);
    checkO(settledVictim.entry.reason.includes(`pid ${victim.child.pid}`)
      && settledVictim.entry.reason.includes(`pid ${victim.gate}`) && /slot stays held/.test(settledVictim.entry.reason),
    `the row names the dead holder and the process it is holding the slot for: ${settledVictim.entry.reason}`);
    const refused = laneSync(['reconcile', '--id', String(victim.grant), '--evidence', 'it looked idle']);
    checkO(refused.code === 1 && refused.stderr.includes(`pid ${victim.gate}`)
      && /still burning cores/.test(refused.stderr),
    `a reconcile is refused while a process the holder started is alive: ${refused.stderr.trim()}`);
    await stopDetached(victim.gate);
  } else {
    strays.delete(victim.gate);
    checkO(settledVictim.entry.state === 'orphaned' && settledVictim.snapshot.slots_held === 1,
      `dead roots still require explicit owner drain evidence: ${settledVictim.entry.state}`);
  }
  const drainedVictim=laneSync(['reconcile','--id',String(victim.grant),'--evidence','owned victim gate and caller stopped; fixture descendants observed absent']);
  checkO(drainedVictim.code===0,'explicit owner drain evidence settles a cancelled acquisition');
  const freed = await until(async () => {
    const snapshot = status();
    return snapshot.slots_held === 0 ? snapshot : null;
  }, 'the slot to be released once nothing the holder started runs');
  const freedRow = entryOf(freed, victim.grant);
  checkO(freedRow.state === 'abandoned' && /reconciled/.test(freedRow.reason),
    `the slot is freed by proof of death and the row says what it saw: ${freedRow.reason}`);

  // 7b. The watchdog itself killed: the same question asked from a fresh process, and the
  //     documented reconcile path as the only way out of the row it leaves.
  const unwatched = await caller('acquire-no-watchdog');
  heldBy(unwatched);
  await stopDetached(unwatched.acquirer);
  await stopCaller(unwatched);
  checkO(!pidAlive(unwatched.child.pid) && !pidAlive(unwatched.acquirer),
    'both caller and watchdog are gone before the fresh status process runs');
  checkO(pidAlive(unwatched.gate), 'the second gate outlived its caller as well');
  const readUnwatched = status();
  const unwatchedRow = entryOf(readUnwatched, unwatched.grant);
  checkO(unwatchedRow.state === 'orphaned' && readUnwatched.slots_held === 1
    && readUnwatched.reconciled.some(move => move.id === unwatched.grant && move.state === 'orphaned'),
    `a fresh reconciler holds the slot while the gate survives: ${unwatchedRow.state},`
    + ` ${readUnwatched.slots_held} held`);
  checkO(unwatchedRow.reason.includes(`pid ${unwatched.gate}`),
    `the row names the process the slot is held for: ${unwatchedRow.reason}`);
  const refusedUnwatched = laneSync(['reconcile', '--id', String(unwatched.grant), '--evidence', 'it looked idle']);
  checkO(refusedUnwatched.code === 1 && /still burning cores/.test(refusedUnwatched.stderr),
    `the documented reconcile path refuses while that process runs: ${refusedUnwatched.stderr.trim()}`);
  await stopDetached(unwatched.gate);
  const reconciled = laneSync(['reconcile', '--id', String(unwatched.grant), '--evidence',
    'owned caller, watchdog and detached gate exits observed']);
  checkO(reconciled.code === 0, `the documented reconcile path settles it once the gate is gone:`
    + ` ${reconciled.stderr.trim() || 'exit 0'}`);
  const afterReconcile = status();
  const reconciledRow = entryOf(afterReconcile, unwatched.grant);
  checkO(reconciledRow.state === 'abandoned' && /^reconciled:/.test(reconciledRow.reason)
    && afterReconcile.slots_held === 0,
  `the row records the evidence and the slot is free: ${reconciledRow.reason}`);

  // 7c. This owner knows its quiet fixture started nothing. The observer cannot
  // infer that fact from disappeared roots; explicit owner evidence settles it.
  const quiet = await caller('acquire-no-gate', 'none');
  const quietRow = entryOf(status(), quiet.grant);
  checkO(quietRow?.state === 'running' && quiet.gate === null,
    'a caller that started no gate of its own holds the slot');
  await stopCaller(quiet);
  const quietDrain=laneSync(['reconcile','--id',String(quiet.grant),'--evidence','owned quiet fixture started no gate and its caller exit was observed']);
  checkO(quietDrain.code===0,'a known quiet owner settles its own drain evidence');
  const emptied = await until(async () => {
    const snapshot = status();
    return snapshot.slots_held === 0 ? snapshot : null;
  }, 'the slot of a caller that started nothing to be freed', 20000);
  checkO(entryOf(emptied, quiet.grant).state === 'abandoned',
    `nothing to wait for, so the slot is freed: ${entryOf(emptied, quiet.grant).reason}`);

  // Reconciled owners no longer need a watchdog. Verify the processes actually stop,
  // then retire their PIDs so the fallback cleanup cannot signal a reused PID.
  for (const {acquirer} of [victim, quiet]) {
    await until(() => !pidAlive(acquirer), `watchdog ${acquirer} to exit after reconcile`);
    strays.delete(acquirer);
  }
  checkO(strays.size === 0 && emptied.waiting === 0, 'no detached fixtures or waiters left');
  console.log(`gate lane acquire-mode orphan suite ok (${orphanChecks} checks, 0 skipped; a real`
    + ' caller, a real gate, a kill that does not take it, the lane\'s own watchdog and its'
    + ' documented reconcile path)');
  console.log(`gate lane ok (${checks} checks, 0 skipped; real processes, a real kill, real OS leases,`
    + ' fake gate commands, the repository gate itself not run)');
  console.log(`evidence: ${root}`);
}
main().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
}).finally(() => {
  for (const child of children) { try { killTree(child.pid); } catch {} }
  for (const pid of strays) { try { killTree(pid); } catch {} }
  const unresolved = laneSync(['status']);
  console.error(unresolved.stdout);
});
