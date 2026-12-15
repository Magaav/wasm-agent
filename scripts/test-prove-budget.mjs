#!/usr/bin/env node
// THE PROVE BUDGET (11/12): the slots a prove waits for and the rows each prove runs are ONE decision.
//
// The queue proved two branches at a time (WA_PROVE_SLOTS, default 2) and each prove handed fast.sh no job
// count, so the runner used nproc capped at 8: two proves asked for 16 rows of this node's 10 cores while the
// runner measured an effective parallelism of 2.61. Slots and jobs are now one arithmetic, owned by
// scripts/lib/prove-budget.mjs, and this row judges it as a function of a stated core count (WA_CORES).
//
// It also refuses the two ways this can rot: a solo proof losing the machine (the common case must keep 8
// jobs), and a typo in WA_PROVE_SLOTS asking for more proofs than the box can run.
//
//   node scripts/test-prove-budget.mjs
import fs from 'node:fs';
import {spawnSync} from 'node:child_process';
import path from 'node:path';
import {proveSlots, proveJobs, proveEnvironment} from './lib/prove-budget.mjs';

let checks = 0;
let failed = 0;
const ok = (name, condition, detail) => {
  checks += 1;
  if (condition) return console.log('ok - ' + name);
  failed += 1;
  console.error('NOT ok - ' + name + (detail === undefined ? '' : ': ' + detail));
};
const setEnv = (vars) => {
  for (const key of ['WA_CORES', 'WA_PROVE_SLOTS', 'WA_FAST_JOBS']) delete process.env[key];
  for (const [key, value] of Object.entries(vars)) process.env[key] = String(value);
};

// 1. A solo proof keeps the machine (the common case), and the slots stay within half of it.
for (const cores of [4, 10, 16]) {
  setEnv({WA_CORES: cores});
  const slots = proveSlots();
  const solo = proveJobs(1);
  ok(`${cores} cores alone -> ${solo} jobs (the whole machine, capped at 8)`, solo === Math.min(8, cores), String(solo));
  ok(`${cores} cores -> ${slots} slots, at least 2 and at most half the machine`,
    slots >= 2 && slots <= Math.max(2, Math.floor(cores / 2)), String(slots));
}

// 2. Proves that run together share the machine; the product never passes the cores by more than rounding.
for (const cores of [4, 10, 16]) {
  setEnv({WA_CORES: cores});
  for (const running of [1, 2, 3, 4]) {
    const jobs = proveJobs(running);
    ok(`${cores} cores, ${running} proving -> ${jobs} jobs each stays on the machine`,
      jobs >= 2 && running * jobs <= cores + running, `${running} x ${jobs} on ${cores}`);
  }
}

// 3. More proves really does mean fewer rows each (not the same budget twice).
setEnv({WA_CORES: 10});
const soloJobs = proveJobs(1);
const threeJobs = proveJobs(3);
ok(`one proof takes more rows than three (${soloJobs} vs ${threeJobs})`, threeJobs < soloJobs, `${soloJobs} vs ${threeJobs}`);

// 4. An explicit slot count is honoured; a typo cannot ask for more than half the machine.
setEnv({WA_CORES: 10, WA_PROVE_SLOTS: 1});
ok('WA_PROVE_SLOTS=1 is honoured', proveSlots() === 1, String(proveSlots()));
setEnv({WA_CORES: 10, WA_PROVE_SLOTS: 99});
ok('WA_PROVE_SLOTS=99 is capped at half the cores (5 of 10)', proveSlots() === 5, String(proveSlots()));

// 5. An explicit WA_FAST_JOBS wins, but never past the runner's own cap of 8.
setEnv({WA_CORES: 10, WA_FAST_JOBS: 7});
ok('WA_FAST_JOBS=7 is honoured', proveJobs(1) === 7, String(proveJobs(1)));
setEnv({WA_CORES: 10, WA_FAST_JOBS: 64});
ok('WA_FAST_JOBS=64 is capped at 8', proveJobs(1) === 8, String(proveJobs(1)));

// 6. The environment a prove is really started with carries the decision and its own base tree.
setEnv({WA_CORES: 10});
const env = proveEnvironment({WA_SHIP_FAILED: '/tmp/x'}, 'abc1234', 2, 3);
ok('the prove environment carries WA_FAST_JOBS for three proves', env.WA_FAST_JOBS === String(proveJobs(3)), String(env.WA_FAST_JOBS));
ok('the prove environment keeps the queue environment it was given', env.WA_SHIP_FAILED === '/tmp/x', String(env.WA_SHIP_FAILED));
ok('the prove environment carries its own slot base tree', env.WA_SHIP_BASE === 'abc1234' && env.WA_SHIP_BASE_NAME === 'ship-base-work-2',
  `${env.WA_SHIP_BASE} / ${env.WA_SHIP_BASE_NAME}`);

// 7. The arithmetic follows the machine: a constant would pass every case above.
setEnv({WA_CORES: 4});
const small = proveSlots();
setEnv({WA_CORES: 16});
const big = proveSlots();
ok('4 cores and 16 cores do not give the same slot count', small !== big, `${small} vs ${big}`);


// 8. EVERY LOCAL IMPORT OF THE QUEUE ENTRY IS ONE OF THE QUEUE'S OWN PATHS. The queue re-executes from a
// SNAPSHOT of the paths its own `landing-paths` verb names when main moves; a snapshot missing an import cannot
// start, and the waiter re-enqueues instead of granting (measured 11/12 with scripts/lib/prove-budget.mjs, and
// 02/12 with proof-records.mjs). The list is read from the queue's own answer, never copied here.
//
// 15/12 (factory-unjam): this case caught proof-forgive.mjs on the land-free tip, but it was never run - no harness
// line named this row, so a 45-minute proof found it instead. It is now `check prove-budget` in scripts/fast.sh,
// and it judges the list the SNAPSHOT is made of (`landing-paths --code`: QUEUE_CODE + QUEUE_CODE_EXTRA), following
// every local import of every file in it, not only the entry's own.
const ROOT = path.join(import.meta.dirname, '..');
const queuePaths = spawnSync(process.execPath, [path.join(import.meta.dirname, 'landing-queue.mjs'), 'landing-paths', '--code'],
  {encoding: 'utf8', cwd: ROOT});
const queueNamed = new Set(String(queuePaths.stdout || '').split('\n').map(l => l.trim()).filter(Boolean));
const missing = [];
const seen = new Set();
const pending = ['scripts/landing-queue.mjs'];
while (pending.length) {
  const file = pending.pop();
  if (seen.has(file)) continue;
  seen.add(file);
  let source = '';
  try { source = fs.readFileSync(path.join(ROOT, file), 'utf8'); } catch { missing.push(file + ' (unreadable)'); continue; }
  source = source.replace(/^\s*\/\/.*$/gm, '').replace(/\/\*[\s\S]*?\*\//g, '');
  for (const m of source.matchAll(/(?:from\s+|import\(\s*)'(\.{1,2}\/[^']+\.m?js)'/g)) {
    const resolved = path.posix.normalize(path.posix.join(path.posix.dirname(file), m[1]));
    if (!queueNamed.has(resolved)) missing.push(resolved + ' (imported by ' + file + ')');
    else pending.push(resolved);
  }
}
ok('every local import the queue entry reaches is in its re-exec snapshot (landing-paths --code)',
  queueNamed.size > 0 && seen.size > 1 && missing.length === 0,
  missing.length ? 'not in landing-paths --code: ' + [...new Set(missing)].join(', ') : 'the queue named no paths');

console.log(failed ? `prove-budget FAILED (${failed} of ${checks})` : `prove-budget ok (${checks} checks)`);
process.exit(failed ? 1 : 0);
