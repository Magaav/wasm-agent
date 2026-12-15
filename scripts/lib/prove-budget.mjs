// THE PROVE BUDGET: how many branches this node proves at once, and how many rows each proof runs at once.
//
// WHY ONE MODULE (11/12). The slots were a fixed 2 and each prove handed fast.sh no job count at all, so the
// runner used its own default - nproc capped at 8 - and two proves together asked for 16 rows of this node's
// 10 cores. Measured on avell the same day: an EFFECTIVE parallelism of 2.61 rows with 8 jobs, which says the
// budget was spent waiting on processes, not filling the cores. A third worker that finished at the same
// moment then waited for one of two slots it could have had.
//
// THE RULE. Slots and jobs are one decision:
//   * slots = about a fifth of the cores (MEASURED 15/12 on avell, 16 cores, 359 proof records: a proof alone took a
//     median 625 s, with 2-3 alongside 812 s, with 4-6 alongside 1417 s - five slots landed no more proofs per hour
//     than three, 5/1417 s against 3/812 s, and each one took 1.7x as long and died more often), never more than half the
//     machine, and WA_PROVE_SLOTS is honoured below that ceiling so a typo cannot ask for 99 proofs;
//   * jobs = cores / the proves that are RUNNING NOW (a fact about live slot holders, passed in), capped at 8.
//     A solo proof is the common case and keeps the whole machine; three proved together get three each;
//   * WA_FAST_JOBS wins over the division, and is still capped at 8 - the runner's own rule.
//
// WHY IT IS NOT IN landing-queue.mjs ANY MORE: that module is a CLI, and importing it runs main() (measured:
// `node -e "import('./scripts/landing-queue.mjs')"` answers with its usage line and exit 75). A row that judges
// this arithmetic must import it without starting a queue.
//
// WA_CORES is a seam for that row (scripts/test-prove-budget.mjs): the arithmetic is judged as a function of a
// stated core count, never of whatever machine happens to run the row.
import os from 'node:os';

export const coreCount = () => {
  const forced = Number(process.env.WA_CORES || 0);
  if (forced > 0) return forced;
  try {
    const n = typeof os.availableParallelism === 'function' ? os.availableParallelism() : os.cpus().length;
    return Math.max(1, Number(n) || 1);
  } catch { return 4; }
};

export const proveSlots = () => {
  const ceiling = Math.max(1, Math.floor(coreCount() / 2));
  const asked = Number(process.env.WA_PROVE_SLOTS || 0);
  const wanted = asked > 0 ? asked : Math.max(2, Math.round(coreCount() / 5));
  return Math.max(1, Math.min(wanted, ceiling));
};

export const proveJobs = (running = 1) => {
  const asked = Number(process.env.WA_FAST_JOBS || 0);
  const wanted = asked > 0 ? asked : Math.round(coreCount() / Math.max(1, Number(running) || 1));
  return Math.max(2, Math.min(8, wanted));
};

// THE ENVIRONMENT OF ONE PROVE: the queue's own checks environment, its own base tree and slot, and its share of
// the cores. It takes the base environment as an argument, so this module knows nothing about a repository.
export function proveEnvironment(baseEnv, base, slot, running = 1) {
  return {...baseEnv, WA_SHIP_BASE: base, WA_SHIP_BASE_NAME: 'ship-base-work-' + slot,
    WA_FAST_JOBS: String(proveJobs(running))};
}
