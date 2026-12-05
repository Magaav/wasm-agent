#!/usr/bin/env node
// What a dead lander leaves behind, and what a holder may spend: an unpushed landing merge finished or rolled back
// and kept on a rescue ref, the bound that stops checks running past it, the bound that must not measure load,
// and the free lease with ships waiting that the board has to name.
//
// Row: `check landing-queue-recovery node scripts/test-landing-queue-recovery.mjs` (scripts/fast.sh). Every part builds its own fixture
// repository, ledger and home (scripts/lib/landing-queue-fixture.mjs), so the parts run in parallel and share nothing.
import fs from 'node:fs';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {DatabaseSync} from 'node:sqlite';
import {createQueueFixture, detachUnderWaCli} from './lib/landing-queue-fixture.mjs';

await detachUnderWaCli(import.meta.url);
const fx = createQueueFixture({part: 'recovery'});
const {WORK, ORIGIN, CANONICAL, SESSION, check, git, q, qJson, lander, release, fixture, branch, waitUntilFree} = fx;

// ---- 6. a dead lander's unpushed merge is finished or rolled back, recorded ----------------------
function deadMergeRecovery() {
  const made = (name) => {
    git(CANONICAL, 'checkout', '-q', '-b', name, 'main');
    fs.writeFileSync(path.join(CANONICAL, 'docs', `${name.replace(/\//g, '-')}.md`), '# dead lander\n');
    git(CANONICAL, 'add', '-A');
    git(CANONICAL, 'commit', '-q', '-m', `${name}: a change`);
    git(CANONICAL, 'checkout', '-q', 'main');
    git(CANONICAL, 'merge', '-q', '--no-ff', '-m', `merge(${name}): a merge the lander never pushed`, name);
    return git(CANONICAL, 'rev-parse', 'HEAD').trim();
  };
  const before = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  // ONLY A DECIDED MERGE IS FINISHED (Fable 01/12; this case moved by that rule - until then a merge with no row at
  // all was pushed here). A holder that recorded push-decided for exactly its merge and then died: its row is held
  // by an acquire that has exited (reclaimed at the next pass), and the decision row is written as commandLand does.
  const decidedGrant = q(['acquire', '--branch', 'change/dead-lander', '--owner', SESSION, '--no-wait']);
  const decidedId = Number((/#(\d+)/.exec(decidedGrant.stdout) || [])[1]);
  const merged = made('change/dead-lander');
  {
    const qdb = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'));
    qdb.prepare("INSERT INTO log(at,queue_id,action,detail) VALUES(?,?,'push-decided',?)").run(Math.floor(Date.now() / 1000), decidedId, merged);
    // What reclaimPass writes for a holder whose lease is gone (the fixture's row never held one: --no-wait).
    qdb.prepare("UPDATE queue SET state='reclaimed', reason='fixture: holder pid gone after its push decision' WHERE id=?").run(decidedId);
    qdb.close();
  }
  check('the fixture has a decided, unpushed landing merge and no live holder', Boolean(decidedId) && merged !== before && qJson(['status']).holder === null,
    decidedGrant.stdout + decidedGrant.stderr);
  const reported = qJson(['status']);
  check('status reports the unpushed merge without touching it',
    reported.recovery && reported.recovery.action === 'would_push' && reported.recovery.branch === 'change/dead-lander',
    JSON.stringify(reported.recovery));
  check('status did not push anything', git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === before);
  const next = q(['acquire', '--branch', 'change/after-dead', '--owner', SESSION, '--no-wait']);
  check('the next acquire finishes the dead holder\'s push', /NOT granted/.test(next.stdout), next.stdout + next.stderr);
  check('the push is the dead holder\'s merge, read back', git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === merged);
  const history = q(['history', '--limit', '20']);
  check('the recovery is recorded with the reason and the commit',
    /recovered: finished the push of a dead holder's landing merge: change\/dead-lander at [0-9a-f]{12}/.test(history.stdout), history.stdout);

  // A merge no landing row names was decided by nobody: rolled back and kept, never pushed (Fable 01/12).
  const nobodyBefore = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  const orphan = made('change/nobody-decided');
  const orphanAcq = q(['acquire', '--branch', 'change/after-nobody', '--owner', SESSION, '--no-wait']);
  check('a merge nobody decided is rolled back, not pushed', git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === nobodyBefore
    && /rolled back a dead holder's unpushed landing merge change\/nobody-decided/.test(orphanAcq.stdout), orphanAcq.stdout + orphanAcq.stderr);
  check('...and kept on its rescue ref', git(CANONICAL, 'rev-parse', `refs/wa/recovered/${orphan.slice(0, 12)}`).trim() === orphan);
  git(CANONICAL, 'checkout', '-q', 'main');

  // The same residue, a push that cannot be made: roll back and keep the commit reachable.
  const rolled = made('change/dead-unpushed');
  const remote = git(CANONICAL, 'remote', 'get-url', 'origin').trim();
  git(CANONICAL, 'remote', 'set-url', 'origin', path.join(WORK, 'missing-origin.git'));
  const after = q(['acquire', '--branch', 'change/after-rollback', '--owner', SESSION, '--no-wait']);
  git(CANONICAL, 'remote', 'set-url', 'origin', remote);
  check('an unpushable merge is rolled back rather than left blocking the tree',
    /rolled back a dead holder's unpushed landing merge/.test(after.stdout), after.stdout + after.stderr);
  check('the rollback puts the tree back on origin/main',
    git(CANONICAL, 'rev-parse', 'HEAD').trim() === git(ORIGIN, 'rev-parse', 'refs/heads/main').trim());
  check('the rolled-back merge is kept on a rescue ref, never destroyed',
    git(CANONICAL, 'rev-parse', `refs/wa/recovered/${rolled.slice(0, 12)}`).trim() === rolled);
  check('the rollback is in the durable log',
    /recovered: rolled back a dead holder's unpushed landing merge/.test(q(['history', '--limit', '10']).stdout));
  git(CANONICAL, 'checkout', '-q', 'main');

  // 30/11 (#176 -> #177): a merge whose OWN landing ended abandoned is not a dead holder's decision to push. The
  // next acquire rolls it back and keeps it on a ref; origin/main does not move.
  const grant = q(['acquire', '--branch', 'change/gave-up', '--owner', SESSION, '--no-wait']);
  const grantedId = (/#(\d+)/.exec(grant.stdout) || [])[1];
  check('the fixture holds a row for the branch', Boolean(grantedId), grant.stdout + grant.stderr);
  q(['release', '--id', grantedId, '--result', 'abandoned', '--evidence', 'its checks never ran']);
  const originBefore = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  const gaveUp = made('change/gave-up');
  const told = qJson(['status']);
  check('status says the merge of an abandoned landing would be rolled back, not pushed',
    told.recovery && told.recovery.action === 'would_roll_back', JSON.stringify(told.recovery));
  q(['acquire', '--branch', 'change/after-gave-up', '--owner', SESSION, '--no-wait']);
  check('origin/main did not move: an abandoned landing is never pushed by recovery',
    git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === originBefore);
  check('the canonical tree is back on origin/main',
    git(CANONICAL, 'rev-parse', 'HEAD').trim() === originBefore);
  check('and the merge is kept reachable',
    git(CANONICAL, 'rev-parse', `refs/wa/recovered/${gaveUp.slice(0, 12)}`).trim() === gaveUp);
  git(CANONICAL, 'checkout', '-q', 'main');
}


// A HOLDER HAS A BOUND (Fable 01/12: #236 held the lease 3007 s under "expires in 1800s"). Checks that run past it
// are stopped by process group, the merge is rolled back, the refusal is checks_overrun (not a verdict), and the
// phases row says where the seconds went.
async function holderBound() {
  await waitUntilFree();
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  branch('change/slow-checks', 'scripts/slow-checks.sh', 'echo slow\n');
  const t0 = Date.now();
  const slow = q(['land', '--branch', 'change/slow-checks', '--owner', SESSION, '--checks', 'sleep 60; echo never'], {env: {WA_LANDING_CHECKS_BOUND: '2'}});
  const secs = (Date.now() - t0) / 1000;
  check('checks past the holder bound are stopped and refused as checks_overrun', slow.status === 75 && /checks_overrun: .*bound of 2s/.test(slow.stdout + slow.stderr), slow.stdout + slow.stderr);
  check('...within the bound plus the stop, not the command\'s 60 s', secs < 40, `${secs}s`);
  check('...nothing reached main', spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:scripts/slow-checks.sh']).status !== 0);
  const ph = qJson(['history', '--limit', '30']).find(e => e.action === 'phases' && /"checks":\d+/.test(e.detail || ''));
  check('...and the phases row counts the checks it spent', Boolean(ph), JSON.stringify(ph));
}

// THE BOUND MUST NOT MEASURE LOAD (law 7, Fable 01/12): past the bound with load1 at or above the overrun load, the
// run goes on one bound at a time while it prints, lands, and the row says it was slow under load. A HOLDER IS
// STOPPED FOR NO PROGRESS, NEVER FOR ELAPSED TIME (Fable 01/12: #297 was stopped at 2x900 s under load 23, printing).
async function boundUnderLoad() {
  for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  branch('change/slow-under-load', 'scripts/slow-under-load.sh', 'echo s\n');
  const r = q(['land', '--branch', 'change/slow-under-load', '--owner', SESSION, '--checks', 'sleep 5; echo done'], {env: {WA_LANDING_CHECKS_BOUND: '3', WA_LANDING_OVERRUN_LOAD: '0'}});
  const o = r.stdout + r.stderr;
  check('a run past its bound under load goes on and lands', r.status === 0 && /slow under load [0-9.]+: past the 3s bound [0-9]+ time\(s\); it went on while it made progress/.test(o), o);
  check('...and the row records it (json)', qJson(['history', '--limit', '20']).some(e => e.action === 'slow-under-load' && /"bound":3/.test(e.detail || '')));
  // Past TWICE the bound, still printing: it goes on and lands (the old rule stopped it at 2x).
  for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  branch('change/slow-and-printing', 'scripts/slow-and-printing.sh', 'echo p\n');
  const p = q(['land', '--branch', 'change/slow-and-printing', '--owner', SESSION, '--checks', 'for i in 1 2 3 4 5; do echo row $i; sleep 2; done'], {env: {WA_LANDING_CHECKS_BOUND: '3', WA_LANDING_OVERRUN_LOAD: '0'}});
  const po = p.stdout + p.stderr;
  check('a run past twice its bound under load that is still printing is not stopped: it lands', p.status === 0 && /past the 3s bound [2-9] time\(s\); it went on/.test(po), po);
  // Past the bound under load with NO output since the last look: no progress, stopped.
  for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  branch('change/slow-and-silent', 'scripts/slow-and-silent.sh', 'echo q\n');
  const n = q(['land', '--branch', 'change/slow-and-silent', '--owner', SESSION, '--checks', 'echo start; sleep 14; echo late'], {env: {WA_LANDING_CHECKS_BOUND: '3', WA_LANDING_OVERRUN_LOAD: '0', WA_STALL_S: '4', WA_STALL_POLL_S: '1'}});
  const no = n.stdout + n.stderr;
  check('a run under load with no progress (no output, no CPU) is stopped by the no-progress watchdog, as an overrun', n.status !== 0 && /checks_overrun: the checks made no progress/.test(no), no);
}
// THE LEASE MUST NEVER IDLE WHILE SHIPS WAIT (Fable 01/12): the board says how long it has been free with ships waiting.
async function leaseIdle() {
  await waitUntilFree();
  const wd = path.join(CANONICAL, '.git', 'wa-factory', 'offlease-waiters');
  fs.mkdirSync(wd, {recursive: true});
  const wf = path.join(wd, `${process.pid}.json`);
  fs.writeFileSync(wf, JSON.stringify({since: Math.floor(Date.now() / 1000), branch: 'change/idle-probe', rank: 3}));
  const st = q(['status']).stdout;
  fs.rmSync(wf, {force: true});
  check('a free lease with a ship waiting says how long it has idled', /lease idle \d+ s while [1-9]\d* wait \(lease or off-lease\)/.test(st), st);
}

// ---- a canonical checkout that is only BEHIND origin/main is not diverged (04/12) -------------------------------
function behindIsNotDiverged() {
  const base = git(CANONICAL, 'rev-parse', 'HEAD').trim();
  fs.writeFileSync(path.join(CANONICAL, 'docs', 'moved-by-another-lander.md'), '# main moved\n');
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', 'another lander: main moves');
  git(CANONICAL, 'push', '-q', 'origin', 'HEAD:refs/heads/main');
  git(CANONICAL, 'reset', '-q', '--hard', base);
  git(CANONICAL, 'fetch', '-q', 'origin');
  const recovery = qJson(['status']).recovery;
  check('a canonical checkout only BEHIND origin/main is not diverged: nothing to recover, the lander fast-forwards it',
    !recovery || recovery.action === 'none', JSON.stringify(recovery));
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
}

await fx.run(async () => {
  fixture();
  behindIsNotDiverged();
  deadMergeRecovery();
  await holderBound();
  await boundUnderLoad();
  await leaseIdle();
});
