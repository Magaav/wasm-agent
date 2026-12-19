#!/usr/bin/env node
// Who may land, and a row that ends while it waits: the orchestrator's lane and the token that marks it, a revert
// re-judged at its turn, a refused landing that never reaches main, a waiting row withdrawn by its own verb, a
// waiter re-executed from the code main moved to, and a gate that cannot run said to be unknown.
//
// Row: `check landing-queue-lane node scripts/test-landing-queue-lane.mjs` (scripts/fast.sh). Every part builds its own fixture
// repository, ledger and home (scripts/lib/landing-queue-fixture.mjs), so the parts run in parallel and share nothing.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {DatabaseSync} from 'node:sqlite';
import {createQueueFixture, detachUnderWaCli} from './lib/landing-queue-fixture.mjs';

await detachUnderWaCli(import.meta.url);
// Exercise the launch environment that masked reexec on main 3b00115cd.
const fx = (() => {
  const saved = {...process.env};
  const flags = {WA_LANDING_REEXEC_DEPTH: '5', WA_LANDING_NO_REEXEC: '1'};
  Object.assign(process.env, flags);
  try { return createQueueFixture({part: 'lane'}); }
  finally {
    for (const key of Object.keys(flags)) {
      if (saved[key] === undefined) delete process.env[key];
      else process.env[key] = saved[key];
    }
  }
})();
const {CLI, WORK, ORIGIN, CANONICAL, SIDE, ENV, SESSION, OTHER, check, git, q, qJson, rowIdOf, lander, waitFor, release, fixture, branch, upstreamMove, waitUntilFree, endHolder} = fx;

  // MEASURED 26/11 21:46Z: a worker ran `land --branch change/codemode-seam-leaves-the-host` from its own worktree; the
  // merge went into the canonical checkout and the unpushed merge 5ed64ea4 blocked the install. The four cases below
  // are the brief's three plus the two shapes that are not a caller's identity but a caller's TREE.
  function laneOnly() {
    const headBefore = git(CANONICAL, 'rev-parse', 'HEAD').trim();
    const reflogBefore = git(CANONICAL, 'reflog', '--format=%H %gs', '-n', '40');
    const reflogAfter = () => git(CANONICAL, 'reflog', '--format=%H %gs', '-n', '40');

    // 10a. A WORKER SESSION IS REFUSED BY NAME, and nothing in the canonical checkout moves.
    const worker = q(['land', '--branch', 'change/lane-probe', '--owner', SESSION, '--checks', 'echo never'],
      {env: {WA_SESSION: '0f0f0f0f-1111-2222-3333-444444444444'}});
    check('a worker session cannot land', worker.status === 75 && /landing is the orchestrator's/.test(worker.stderr), worker.stderr);
    check('the refusal names the marker that made it a worker', /WA_SESSION is set/.test(worker.stderr), worker.stderr);
    check('and it names the way forward: READY <sha> in the ready file', /write READY <sha> in your ready file/.test(worker.stderr), worker.stderr);
    check('a refused land leaves the canonical HEAD where it was', git(CANONICAL, 'rev-parse', 'HEAD').trim() === headBefore);
    check('and leaves the canonical reflog untouched', reflogAfter() === reflogBefore);

    // 10b. THE OTHER MARKERS, so no spelling of \"this is a turn\" is missed.
    for (const marker of ['WASM_AGENT_SESSION_ID', 'WA_SESSION_ID', 'WA_MISSION']) {
      const attempt = q(['land', '--branch', 'change/lane-probe', '--owner', SESSION], {env: {[marker]: 'x'}});
      check(`${marker} is a worker too`, attempt.status === 75 && attempt.stderr.includes(marker), attempt.stderr);
    }
    const inTurn = q(['land', '--branch', 'change/lane-probe', '--owner', SESSION], {env: {WASM_AGENT_IN_TURN: '1'}});
    check('WASM_AGENT_IN_TURN=1 is a worker too', inTurn.status === 75 && /WASM_AGENT_IN_TURN=1/.test(inTurn.stderr), inTurn.stderr);

    // 10c. NO TOKEN, NO LAND - and the refusal says how the lane makes one.
    const tokenless = q(['land', '--branch', 'change/lane-probe', '--owner', SESSION],
      {env: {WASM_AGENT_HOME: path.join(WORK, 'home-without-a-lane')}});
    check('a land without the lane token is refused', tokenless.status === 75 && /lane token/.test(tokenless.stderr), tokenless.stderr);
    check('and the refusal prints the one command that creates it', /head -c 32 \/dev\/urandom/.test(tokenless.stderr), tokenless.stderr);

    // 10d. A TOKEN ANY READER CAN TAKE IS NOT A TOKEN.
    const looseHome = path.join(WORK, 'home-loose-token');
    const looseToken = path.join(looseHome, '.wasm-agent', 'lane', 'land.token');
    fs.mkdirSync(path.dirname(looseToken), {recursive: true});
    fs.writeFileSync(looseToken, 'x'.repeat(40));
    fs.chmodSync(looseToken, 0o644);
    const loose = q(['land', '--branch', 'change/lane-probe', '--owner', SESSION], {env: {WASM_AGENT_HOME: looseHome}});
    check('a world-readable token is refused', loose.status === 75 && /0600 or stricter/.test(loose.stderr), loose.stderr);

    // 10e. THE 21:46Z SHAPE: the queue asked to run FROM A LINKED WORKTREE of the canonical checkout.
    const workerTree = path.join(WORK, 'wt-worker');
    git(CANONICAL, 'branch', '-f', 'change/lane-probe', headBefore);
    git(CANONICAL, 'worktree', 'add', '--force', workerTree, 'change/lane-probe');
    const fromWorktree = spawnSync(process.execPath, [CLI, 'land', '--branch', 'change/lane-probe', '--owner', SESSION,
      '--repo', workerTree], {encoding: 'utf8', env: ENV, timeout: 120000});
    check('a land run from a linked worktree of the canonical checkout is refused',
      fromWorktree.status === 75 && /linked WORKTREE/.test(fromWorktree.stderr), fromWorktree.stderr);
    check('and that refusal still leaves the canonical checkout untouched',
      git(CANONICAL, 'rev-parse', 'HEAD').trim() === headBefore && reflogAfter() === reflogBefore);

    // 10f. A BASELINE MEASURED ON DEMAND MOVES THE CANONICAL CHECKOUT, SO IT IS THE LANE'S TOO - while `--record`,
    // which only reads a log, stays open because it moves nothing.
    const measure = q(['baseline', '--measure', '--command', 'echo never-runs'], {env: {WA_SESSION: '0f0f0f0f-1111-2222-3333-444444444444'}});
    check('a worker cannot measure a baseline in the canonical checkout',
      measure.status === 75 && /baseline --measure/.test(measure.stderr) && /landing is the orchestrator's/.test(measure.stderr), measure.stderr);
    check('and a refused baseline leaves the canonical HEAD where it was', git(CANONICAL, 'rev-parse', 'HEAD').trim() === headBefore);
    const recordLog = path.join(WORK, 'baseline-log');
    fs.writeFileSync(recordLog, 'not a test run: nothing named, nothing passed\n');
    const recordOnly = q(['baseline', '--record', recordLog], {env: {WA_SESSION: '0f0f0f0f-1111-2222-3333-444444444444'}});
    // The log this row writes names nothing, so `--record` refuses it for ITS reason (baseline_log_unnamed): what is
    // asserted is that the refusal is not the LANE's, which is what "stays open" means. A check on the exit code alone
    // would pass for any refusal at all - measured, because that is exactly what the first version did.
    check('and recording a log stays open to a worker (its refusal, if any, is not the lane\'s)',
      !/landing is the orchestrator's/.test(recordOnly.stderr), recordOnly.stderr);

    // 10g. --DRY-RUN FROM A WORKER IS ALLOWED: it merges and pushes nothing, and it is how a worker checks its branch.
    const dry = q(['land', '--branch', 'change/lane-probe', '--owner', SESSION, '--dry-run'],
      {env: {WA_SESSION: '0f0f0f0f-1111-2222-3333-444444444444'}});
    check('a worker may dry-run', dry.status === 0, `${dry.stdout}\n${dry.stderr}`);
    check('the dry run merged and pushed nothing',
      git(CANONICAL, 'rev-parse', 'HEAD').trim() === headBefore && git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === headBefore);
    git(CANONICAL, 'worktree', 'remove', '--force', workerTree);
  }

// A REVERT IS RE-JUDGED AT ITS TURN (Fable 01/12). The row is "fixed exists at the tip": red at A, so a revert
// queued there lands; a fix lands at B; the next revert, decided before B, re-runs the row at its turn on B's tip,
// finds it green and withdraws itself - named, exit 4, nothing merged. --rejudge on any other branch is refused.
async function rejudge() {
  const judgeFile = path.join(WORK, 'judge-x.sh');
  fs.writeFileSync(judgeFile, `#!/bin/sh\n# the row x: green when the tip it is given has the fix\ngit -C ${JSON.stringify(CANONICAL)} cat-file -e "$1:fixed" 2>/dev/null && exit 0; exit 1\n`);
  const judge = `sh ${JSON.stringify(judgeFile)}`;
  const HEALTH = `health@${os.hostname()}`;
  branch('factory/revert-aaaaaaaaaaaa', 'docs/revert-a.md', '# revert a\n');
  const atA = q(['land', '--branch', 'factory/revert-aaaaaaaaaaaa', '--owner', HEALTH, '--checks', 'echo fixture-checks-ran',
    '--rejudge', judge, '--rejudge-row', 'x']);
  check('red at its turn: the revert lands', atA.status === 0 && /re-judged at [0-9a-f]{12}: x is still red; the revert lands/.test(atA.stdout + atA.stderr), atA.stdout + atA.stderr);
  branch('change/the-fix', 'fixed', 'the fix\n');
  const fix = q(['land', '--branch', 'change/the-fix', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('the fix lands at B', fix.status === 0, fix.stdout + fix.stderr);
  const atB = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  branch('factory/revert-bbbbbbbbbbbb', 'docs/revert-b.md', '# revert b\n');
  const late = q(['land', '--branch', 'factory/revert-bbbbbbbbbbbb', '--owner', HEALTH, '--checks', 'echo fixture-checks-ran',
    '--rejudge', judge, '--rejudge-row', 'x']);
  check('green at its turn: the revert withdraws itself (exit 4)', late.status === 4, late.stdout + late.stderr);
  check('...named, with the row and the tip', new RegExp(`revert of bbbbbbbbbbbb withdrawn: x is green at ${atB.slice(0, 12)}`).test(late.stdout + late.stderr), late.stdout + late.stderr);
  check('...and nothing was merged or pushed', git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === atB && git(CANONICAL, 'rev-parse', 'HEAD').trim() === atB);
  const row = qJson(['history', '--limit', '20']).find(r => r.action === 'withdrawn');
  check('the queue history records it as withdrawn', Boolean(row) && /withdrawn: x is green/.test(row.detail || ''), JSON.stringify(row));
  branch('change/not-a-revert', 'docs/not-a-revert.md', '# no\n');
  const wrong = q(['land', '--branch', 'change/not-a-revert', '--owner', SESSION, '--checks', 'echo fixture-checks-ran', '--rejudge', 'true']);
  check('--rejudge on a branch that is not a health revert is refused', wrong.status === 75 && /rejudge_not_a_revert/.test(wrong.stderr), wrong.stdout + wrong.stderr);
  check('...before anything merged', git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === atB);
}

// A REFUSED LANDING NEVER REACHES MAIN (Fable 01/12; red before the fix). Measured 30/11: #219 held the lease and was
// in its checks; #220's ENQUEUE ran the dead-holder recovery, which pushed #219's merge; #219 was refused, and #220
// landed on top of it. Here: A merges and waits in its checks, B enqueues meanwhile, A is refused, B lands - and
// origin/main never contains A's merge.
async function refusedLanding() {
  branch('change/refused-a', 'lua/core/refused_a.lua', 'return "a"\n');
  const goA = path.join(WORK, 'go-a');
  const checksA = `if [ -f lua/core/refused_a.lua ]; then while [ ! -f ${goA} ]; do sleep 0.2; done; echo "FAIL fixture-a (exit 1): a contract check only A fails"; exit 1; fi; echo fixture-checks-ran`;
  const originBeforeA = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  const landerA = lander(['land', '--branch', 'change/refused-a', '--owner', SESSION, '--checks', checksA]);
  const outA = await waitFor(landerA, /merged change\/refused-a into main at ([0-9a-f]{12})/, 'A to merge and start its checks', 60000);
  const mergeA = git(CANONICAL, 'rev-parse', /merged change\/refused-a into main at ([0-9a-f]{12})/.exec(outA)[1]).trim();
  // B is cut from origin/main (the 30/11 case: #220's branch was its own worktree's, off origin/main).
  git(CANONICAL, 'fetch', '-q', 'origin');
  git(CANONICAL, 'branch', 'change/after-a', 'origin/main');
  {
    const wt = path.join(WORK, 'after-a-wt');
    git(CANONICAL, 'worktree', 'add', '-q', wt, 'change/after-a');
    fs.writeFileSync(path.join(wt, 'docs/after-a.md'), '# after a\n');
    git(wt, 'add', '-A'); git(wt, 'commit', '-q', '-m', 'change/after-a: a change');
    git(CANONICAL, 'worktree', 'remove', '--force', wt);
  }
  // B2 is cut from the tree a landing HOLDS WHILE A RUNS: it carries A's unvetted merge. That tree is the LANE now
  // (EVOLUTION-PLAN section 4): a landing merges in <git common dir>/wa-factory/lane-tree, never in the canonical
  // checkout, so the held tree is the lane and the hazard is reproduced there. The refusal below is the same one, by the
  // same fact - a branch that carries a landing's merge that never landed.
  const laneHeld = git(path.join(git(CANONICAL, 'rev-parse', '--path-format=absolute', '--git-common-dir').trim(), 'wa-factory', 'lane-tree'), 'rev-parse', 'HEAD').trim();
  check('...the tree A holds is the lane, not the canonical checkout, and it holds A\'s merge',
    laneHeld === mergeA && git(CANONICAL, 'rev-parse', 'HEAD').trim() === originBeforeA,
    `lane ${laneHeld}, A's merge ${mergeA}, canonical ${git(CANONICAL, 'rev-parse', 'HEAD').trim()}, origin base ${originBeforeA}`);
  git(CANONICAL, 'branch', 'change/rides-on-a', laneHeld);
  {
    const wt = path.join(WORK, 'rides-on-a-wt');
    git(CANONICAL, 'worktree', 'add', '-q', wt, 'change/rides-on-a');
    fs.writeFileSync(path.join(wt, 'docs/rides-on-a.md'), '# rides on a\n');
    git(wt, 'add', '-A');
    git(wt, 'commit', '-q', '-m', 'change/rides-on-a: docs/rides-on-a.md');
    git(CANONICAL, 'worktree', 'remove', '--force', wt);
  }
  const landerB = lander(['land', '--branch', 'change/after-a', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  await waitFor(landerB, /enqueued/, 'B to enqueue while A is in its checks');
  await new Promise(resolve => setTimeout(resolve, 1500));
  const originDuringA = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  fs.writeFileSync(goA, 'go\n'); // release A before judging, so a red here never leaves A waiting forever
  check('B\'s enqueue does not push A\'s merge while A\'s checks run', originDuringA === originBeforeA,
    `origin/main is ${originDuringA}, A's merge is ${mergeA}`);
  await landerA.ended;
  check('A is refused by its checks', landerA.code === 75 && /checks_failed/.test(landerA.out), `code ${landerA.code}: ${landerA.out.slice(-1500)}`);
  check('...and its refusal proves the rollback', /rolled back to [0-9a-f]{12} \(HEAD == [0-9a-f]{12}, proven\)/.test(landerA.out), landerA.out);
  await landerB.ended;
  check('B is granted and lands', landerB.code === 0, landerB.out);
  const mainAfter = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  check('B\'s pushed history does not contain A\'s merge',
    spawnSync('git', ['-C', CANONICAL, 'merge-base', '--is-ancestor', mergeA, mainAfter]).status === 1, `main ${mainAfter} contains ${mergeA}`);
  check('...and B\'s merge sits directly on the base A started from', git(CANONICAL, 'rev-parse', `${mainAfter}^1`).trim() === originBeforeA);
  const rides = q(['land', '--branch', 'change/rides-on-a', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a branch that carries a refused landing\'s merge is refused before its push, by name',
    rides.status === 75 && /push_range_foreign: the pushed range carries 1 other landing merge/.test(rides.stderr) && rides.stderr.includes(mergeA.slice(0, 12)), rides.stdout + rides.stderr);
  check('...and origin/main still does not contain A\'s merge',
    spawnSync('git', ['-C', CANONICAL, 'merge-base', '--is-ancestor', mergeA, git(ORIGIN, 'rev-parse', 'refs/heads/main').trim()]).status === 1);
  check('...and its rollback is proven', /HEAD == [0-9a-f]{12}, proven/.test(rides.stderr + rides.stdout), rides.stdout + rides.stderr);
  // BY FACT, NOT ONLY BY SUBJECT (Fable 01/12): the same unlanded merge under a reworded subject. The queue's log knows
  // every merge it made by sha; the fixture records the reworded commit as A's merge, which is what the log would say
  // had the queue written that subject itself.
  const aId = Number((/#(\d+)/.exec(landerA.out) || [])[1]);
  const parentsA = git(CANONICAL, 'rev-list', '--parents', '-n', '1', mergeA).trim().split(' ').slice(1);
  const reworded = spawnSync('git', ['-C', CANONICAL, 'commit-tree', `${mergeA}^{tree}`, ...parentsA.flatMap(p => ['-p', p]), '-m', 'tidy docs'],
    {encoding: 'utf8', env: {...process.env, GIT_AUTHOR_NAME: 'f', GIT_AUTHOR_EMAIL: 'f@x', GIT_COMMITTER_NAME: 'f', GIT_COMMITTER_EMAIL: 'f@x'}}).stdout.trim();
  const fdb = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'));
  fdb.prepare("INSERT INTO log(at, queue_id, action, detail) VALUES (?, ?, 'merged', ?)").run(Math.floor(Date.now() / 1000), aId, reworded);
  fdb.close();
  git(CANONICAL, 'branch', '-f', 'change/rides-reworded', reworded);
  const rides2 = q(['land', '--branch', 'change/rides-reworded', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a foreign merge with a reworded subject is still refused, by the queue\'s own record',
    rides2.status === 75 && /push_range_foreign/.test(rides2.stdout + rides2.stderr) && new RegExp(`the queue's merge for #${aId}`).test(rides2.stdout + rides2.stderr), rides2.stdout + rides2.stderr);
  check('...and origin/main still does not contain it',
    spawnSync('git', ['-C', CANONICAL, 'merge-base', '--is-ancestor', reworded, git(ORIGIN, 'rev-parse', 'refs/heads/main').trim()]).status === 1);
  // THE FACT OUTLIVES THE ROW IT NAMES (Fable 02/12, amendment 16:45:39Z): the log records a merge for a queue id that is
  // not in the queue table at all (pruned, or deleted by hand). Read with the inner join this was no longer a fact and the
  // merge rode along; a missing row is not a landing, and nobody will ever undo the record of it.
  git(CANONICAL, 'checkout', '-q', '-b', 'change/orphan-move', 'main');
  fs.writeFileSync(path.join(CANONICAL, 'docs/orphan-move.md'), '# orphan move\n');
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', 'change/orphan-move: a change');
  git(CANONICAL, 'checkout', '-q', '-b', 'change/orphan-row', 'main');
  git(CANONICAL, 'merge', '-q', '--no-ff', '-m', 'tidy docs', 'change/orphan-move');
  git(CANONICAL, 'checkout', '-q', 'main');
  const orphan = git(CANONICAL, 'rev-parse', 'change/orphan-row').trim();
  const goneId = 640000;
  const gdb = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'));
  gdb.prepare("INSERT INTO log(at, queue_id, action, detail) VALUES (?, ?, 'merged', ?)").run(Math.floor(Date.now() / 1000), goneId, orphan);
  const rowGone = gdb.prepare('SELECT COUNT(*) AS n FROM queue WHERE id=?').get(goneId);
  gdb.close();
  check('the fixture records the merge for a queue id that has no row', Number(rowGone.n) === 0, JSON.stringify(rowGone));
  const gone = q(['land', '--branch', 'change/orphan-row', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a recorded merge whose queue row is gone is still refused, by the fact',
    gone.status === 75 && /push_range_foreign/.test(gone.stdout + gone.stderr) && new RegExp(`the queue's merge for #${goneId}`).test(gone.stdout + gone.stderr), gone.stdout + gone.stderr);
  check('...and it is named as a row that is gone, not as a landing',
    /whose row is gone/.test(gone.stdout + gone.stderr), gone.stdout + gone.stderr);
  check('...and origin/main does not contain it',
    spawnSync('git', ['-C', CANONICAL, 'merge-base', '--is-ancestor', orphan, git(ORIGIN, 'rev-parse', 'refs/heads/main').trim()]).status === 1);
}

// A BRANCH'S OWN MERGE OF ORIGIN/MAIN IS NOT A LANDING MERGE, WHATEVER IT IS CALLED (Fable 02/12; red before the fix).
// Measured 02/12 16:35Z: stack-2b was refused push_range_foreign because node-pid's own merge of origin/main (2c5092aa5)
// carried the subject "merge(change/node-pid-has-one-owner): merge origin/main ..." - wa's own merge writes that form,
// and the queue read a SUBJECT as another landing's merge. It landed by hand (#325) after a subject rewrite on a copy.
// Here: a branch cut from main, origin/main moves under it, and the branch merges origin/main with exactly that subject.
// It LANDS, because the queue's own log records no merge for it - the fact is the only signal that refuses.
async function workerMergeNotForeign() {
  branch('change/worker-merge', 'docs/worker-merge.md', '# worker merge\n');
  // The other landing moves main from the side checkout, which earlier cases left behind: bring it to the remote main
  // first, or its push is rejected and the case proves nothing about the push filter.
  git(SIDE, 'fetch', '-q', 'origin');
  git(SIDE, 'reset', '-q', '--hard', 'origin/main');
  upstreamMove('docs/moved-under.md', '# moved under\n', 'another landing moves main while the worker merges');
  // The canonical checkout catches up the way it does when another node moved main: a fast-forward, nothing merged, so
  // the case is the worker's own merge and not a stale canonical tree (which a land refuses by name before this rule).
  git(CANONICAL, 'merge', '-q', '--ff-only', 'origin/main');
  git(CANONICAL, 'checkout', '-q', 'change/worker-merge');
  git(CANONICAL, 'merge', '-q', '--no-ff', '-m', 'merge(change/worker-merge): merge origin/main into change/worker-merge', 'origin/main');
  git(CANONICAL, 'checkout', '-q', 'main');
  const tip = git(CANONICAL, 'rev-parse', 'change/worker-merge').trim();
  const parents = git(CANONICAL, 'rev-list', '--parents', '-n', '1', tip).trim().split(' ').slice(1);
  check('the case is the queue\'s own form: a two-parent merge whose subject reads merge(<branch>): ',
    parents.length === 2 && /^merge\(change\/worker-merge\): /.test(git(CANONICAL, 'log', '-1', '--format=%s', tip).trim()),
    `${parents.length} parent(s): ${git(CANONICAL, 'log', '-1', '--format=%s', tip).trim()}`);
  const originBefore = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  const landed = q(['land', '--branch', 'change/worker-merge', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a worker merge whose subject copies the queue\'s form LANDS', landed.status === 0, landed.stdout + landed.stderr);
  check('...it is not refused as push_range_foreign', !/push_range_foreign/.test(landed.stdout + landed.stderr), landed.stdout + landed.stderr);
  const mainAfter = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  check('...main advanced and carries what the worker merged, not only its own commit',
    mainAfter !== originBefore && spawnSync('git', ['-C', CANONICAL, 'merge-base', '--is-ancestor', tip, mainAfter]).status === 0
      && spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:docs/worker-merge.md']).status === 0
      && spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:docs/moved-under.md']).status === 0,
    `main ${mainAfter}, worker tip ${tip}`);
}

// A ROW ENDED WHILE IT WAITED IS NEVER GRANTED (Fable 01/12; withdrawing #227 by hand showed it: the waiter left its
// loop and took the lease). A holder keeps the lease; two landers wait; the first one's row is withdrawn from outside.
// When the holder releases, the withdrawn lander exits naming its state, the NEXT waiter is granted and lands, and the
// withdrawn branch never reaches main.
async function withdrawnWaiter() {
  const hold = lander(['acquire', '--branch', 'change/holds', '--owner', SESSION, '--wait-seconds', '60']);
  const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the fixture holder to be granted'));
  branch('change/withdrawn-waiter', 'docs/withdrawn-waiter.md', '# withdrawn\n');
  branch('change/next-waiter', 'docs/next-waiter.md', '# next\n');
  const waiter = lander(['land', '--branch', 'change/withdrawn-waiter', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  const waited = await waitFor(waiter, /#(\d+)[^\n]*waiting/, 'the first waiter to queue behind the holder');
  const waiterId = Number(/#(\d+)[^\n]*waiting/.exec(waited)[1]);
  const next = lander(['land', '--branch', 'change/next-waiter', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  await waitFor(next, /#(\d+)[^\n]*waiting/, 'the second waiter to queue');
  const wdb = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'));
  wdb.prepare("UPDATE queue SET state='withdrawn', reason='fixture: withdrawn from outside' WHERE id=?").run(waiterId);
  wdb.close();
  endHolder(holdId);
  await waiter.ended;
  check('a waiter whose row was withdrawn exits naming the state, without the lease',
    waiter.code === 75 && /ended while waiting: withdrawn/.test(waiter.out) && !/merged change\/withdrawn-waiter/.test(waiter.out), waiter.out);
  await next.ended;
  check('...the next waiter is granted and lands', next.code === 0, next.out);
  check('...and the withdrawn branch never merges into main',
    spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:docs/withdrawn-waiter.md']).status !== 0
      && spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:docs/next-waiter.md']).status === 0);
}

// WITHDRAW IS A VERB (factory law 9, Fable 01/12): the hand UPDATE that withdrew #227 becomes `withdraw`. A waiting row
// withdrawn by the verb: its lander exits naming the state, the log names the writer, the branch never merges. A
// granted row, a missing evidence, and a row already ended are refused.
async function withdrawVerb() {
  const hold = lander(['acquire', '--branch', 'change/w-holds', '--owner', SESSION, '--wait-seconds', '60']);
  const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
  branch('change/w-unwanted', 'docs/w-unwanted.md', '# unwanted\n');
  const unwanted = lander(['land', '--branch', 'change/w-unwanted', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  const queued = await waitFor(unwanted, /#(\d+)[^\n]*waiting/, 'the unwanted branch to queue');
  const unwantedId = Number(/#(\d+)[^\n]*waiting/.exec(queued)[1]);
  const noEvidence = q(['withdraw', '--id', String(unwantedId), '--owner', SESSION]);
  check('withdraw without evidence is refused', noEvidence.status === 75 && /evidence_required|withdraw needs --evidence/.test(noEvidence.stdout + noEvidence.stderr), noEvidence.stdout + noEvidence.stderr);
  const ofHolder = q(['withdraw', '--id', String(holdId), '--owner', SESSION, '--evidence', 'fixture: a holder is not withdrawn']);
  check('a row that holds the lease is not withdrawn', ofHolder.status === 75 && /not_waiting: #\d+ is granted/.test(ofHolder.stdout + ofHolder.stderr), ofHolder.stdout + ofHolder.stderr);
  const done = q(['withdraw', '--id', String(unwantedId), '--owner', SESSION, '--evidence', 'fixture: no longer wanted']);
  check('the verb withdraws a waiting row', done.status === 0 && /withdrawn \(change\/w-unwanted\)/.test(done.stdout + done.stderr), done.stdout + done.stderr);
  const again = q(['withdraw', '--id', String(unwantedId), '--owner', SESSION, '--evidence', 'fixture: twice']);
  check('...a second withdrawal is refused by the state', again.status === 75 && /not_waiting: #\d+ is withdrawn/.test(again.stdout + again.stderr), again.stdout + again.stderr);
  const logged = qJson(['history', '--limit', '30']).find(entry => entry.action === 'withdrawn' && /via landing-queue withdraw/.test(entry.detail || ''));
  check('...and the log names the writer', Boolean(logged), JSON.stringify(logged));
  endHolder(holdId);
  await unwanted.ended;
  check('...its lander exits naming the state, never granted', unwanted.code === 75 && /ended while waiting: withdrawn/.test(unwanted.out), unwanted.out);
  check('...and the withdrawn branch never merges',
    spawnSync('git', ['-C', ORIGIN, 'cat-file', '-e', 'refs/heads/main:docs/w-unwanted.md']).status !== 0);
}

// A WAITER NEVER DECIDES WITH OLD CODE (Fable 01/12). A lander waits; main's queue code changes under it; the next
// grant is made by the new code - the waiter re-executed itself from a snapshot of main, same row, same place.
async function reexec() {
  await waitUntilFree();
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  // THE SHIP CHECK THIS CASE LANDS WITH (the ship part's fixture in the one-file suite): the stub plans what it is
  // told and records the tree it ran in. This part owns its own fixture, so it lands the stub itself.
  branch('change/lane-stub-ship', 'scripts/ship-check.sh', '#!/usr/bin/env bash\nif [ "${1:-}" = --plan ]; then echo "plan ${STUB_PLAN:-full}"; exit 0; fi\necho "$PWD" >> "${STUB_SHIP_RUNS:-/dev/null}"\ncase "$PWD" in *offlease-tree) ;; *) [ "${STUB_SLOW_ON_LEASE:-0}" = 1 ] && sleep 6 ;; esac\necho "stub ship-check green"; exit 0\n');
  q(['land', '--branch', 'change/lane-stub-ship', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  const hold = lander(['acquire', '--branch', 'change/x-holds', '--owner', SESSION, '--wait-seconds', '60']);
  const holdId = rowIdOf(await waitFor(hold, /GRANTED/, 'the holder to be granted'));
  branch('change/reexec', 'scripts/reexec.sh', 'echo r\n');
  git(CANONICAL, 'checkout', '-q', 'main');
  // A SHIP (no --checks): after the re-exec its checks are main's scripts/ship-check.sh in the CANONICAL checkout,
  // not anything next to the snapshot, which holds only the queue's code.
  const shipRuns = path.join(WORK, 'reexec-ship-runs');
  const w = lander(['land', '--branch', 'change/reexec', '--owner', SESSION], {STUB_SHIP_RUNS: shipRuns, STUB_PLAN: 'narrow 1 row(s)'});
  const wId = Number(/#(\d+)[^\n]*waiting/.exec(await waitFor(w, /#(\d+)[^\n]*waiting/, 'the waiter to queue'))[1]);
  // main's queue code moves: the queue's own files, one line different.
  //
  // THE FILES ARE ASKED OF THE QUEUE ITSELF, never spelled here: `landing-paths --code` is the queue's own answer to
  // "what is my code" (QUEUE_CODE, derived from the code, the files a snapshot has to be able to start with, imports and
  // the modules they spawn), so a file the queue adds to that list arrives on the fixture's main with no edit here.
  // A hand-written list of eight files was here, and stack-3b went red on it (02/12 17:06Z): when
  // scripts/parse-check.mjs joined QUEUE_CODE (prove-request-parses-first), main had no copy of it, newerQueueCode()
  // read one missing blob as "this tree has no queue code on main", and the waiter was granted by the OLD code instead
  // of re-executing - the case below measured that as a land on the lease.
  const files = String(spawnSync(process.execPath, [CLI, 'landing-paths', '--code'], {encoding: 'utf8'}).stdout || '')
    .split('\n').filter(Boolean);
  check('(the queue says what its code is, and the answer names its own command line)',
    files.includes('scripts/landing-queue.mjs') && files.length >= 8, JSON.stringify(files));
  const src = path.resolve(path.dirname(CLI), '..');
  for (const f of files) { fs.mkdirSync(path.dirname(path.join(CANONICAL, f)), {recursive: true}); fs.copyFileSync(path.join(src, f), path.join(CANONICAL, f)); }
  fs.appendFileSync(path.join(CANONICAL, 'scripts/landing-queue.mjs'), '\n// fixture: the queue code moved\n');
  git(CANONICAL, 'add', '-A'); git(CANONICAL, 'commit', '-q', '-m', 'fixture: the queue code moves');
  git(CANONICAL, 'push', '-q', 'origin', 'main');
  endHolder(holdId);
  await w.ended;
  const h = qJson(['history', '--limit', '60']).filter(e => e.queue_id === wId);
  const at = a => h.findIndex(e => e.action === a);
  check('a waiter whose queue code moved on main re-executes before it can grant', /re-executing this lander/.test(w.out) && at('reexec') >= 0, w.out + JSON.stringify(h));
  check('...the grant is made by the new code, on the same row', at('granted') >= 0 && h.every(e => e.queue_id === wId) && h.filter(e => e.action === 'enqueued').length === 1 && /resumed by a re-executed lander/.test(w.out), JSON.stringify(h));
  check('...and it lands', w.code === 0 && /landed/.test(w.out), w.out);
  const shipCwd = fs.existsSync(shipRuns) ? fs.readFileSync(shipRuns, 'utf8').trim().split('\n') : [];
  // THE CHECKS RUN IN THE LANE, NOT THE OPERATOR'S CHECKOUT (EVOLUTION-PLAN section 4): a landing's tree is one fixed
  // worktree no session owns, so a session that moves the canonical checkout cannot kill the run - and the run does not
  // happen there at all. Both halves are asserted: in the lane, and never in the canonical checkout.
  const LANE_TREE = path.join(git(CANONICAL, 'rev-parse', '--path-format=absolute', '--git-common-dir').trim(), 'wa-factory', 'lane-tree');
  check('...its ship check ran from the lane tree, after the re-exec, and never from the canonical checkout',
    shipCwd.length >= 1 && shipCwd.every(d => fs.realpathSync(d) === fs.realpathSync(LANE_TREE))
      && !shipCwd.some(d => fs.realpathSync(d) === fs.realpathSync(CANONICAL)), JSON.stringify(shipCwd));
  // Put main back to a tree without the queue's code, so the case below is not run by a snapshot.
  for (const f of files) fs.rmSync(path.join(CANONICAL, f), {force: true});
  git(CANONICAL, 'add', '-A'); git(CANONICAL, 'commit', '-q', '-m', 'fixture: no queue code on main again');
  git(CANONICAL, 'push', '-q', 'origin', 'main');
}

  // A GATE THAT CANNOT BE RUN IS UNKNOWN, NOT A DRIFTING PIN (28/11). The gate is executed from the CANONICAL
// checkout (landing-queue.mjs runs `bash <canonical>/scripts/landing-component-gate.sh`), so the case is a
// canonical tree without it - not a branch that deletes it, which changes nothing. Before the fix the spawn
// exited 127 and the queue blamed a pin nobody had compared to anything. LAST on purpose: it moves the
// fixture's main under every case above.
async function componentGateUnknown() {
  // The branch this case lands was made by the delta case in the one-file suite; this part owns its own fixture.
  branch('change/proven', 'lua/core/z.lua', 'return 7\n');
  fs.unlinkSync(path.join(CANONICAL, 'scripts/landing-component-gate.sh'));
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', 'fixture: no component gate in this tree');
  git(CANONICAL, 'push', '-q', 'origin', 'main');
  const noGate = q(['land', '--branch', 'change/proven', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a tree whose component-pin gate cannot be run is refused as unknown, not as drift',
    noGate.status === 75 && /component_gate_unknown/.test(noGate.stderr) && !/component_not_reproducible/.test(noGate.stderr),
    noGate.stdout + noGate.stderr);
}

await fx.run(async () => {
  fixture();
  laneOnly();
  await rejudge();
  await refusedLanding();
  await workerMergeNotForeign();
  await withdrawnWaiter();
  await withdrawVerb();
  await reexec();
  await componentGateUnknown();
});
