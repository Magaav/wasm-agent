#!/usr/bin/env node
// The lease, the owner and the tree: one lander at a time on one canonical checkout, a killed holder reclaimed
// with a logged reason, a dirty canonical checkout refused by name, and the owner proven to be a harness session
// against the node's ledger. One part of the landing queue's evidence - the others are wired beside this row in
// scripts/fast.sh - and scripts/lib/landing-queue-fixture.mjs is the fixture every part builds for itself.
//
// Row: `check landing-queue node scripts/test-landing-queue.mjs` (scripts/fast.sh). Every part builds its own fixture
// repository, ledger and home (scripts/lib/landing-queue-fixture.mjs), so the parts run in parallel and share nothing.
import fs from 'node:fs';
import path from 'node:path';
import {createQueueFixture, detachUnderWaCli} from './lib/landing-queue-fixture.mjs';

await detachUnderWaCli(import.meta.url);
const fx = createQueueFixture({part: 'lease'});
const {CANONICAL, SESSION, OTHER, check, q, qJson, rowIdOf, lander, waitFor, release, fixture, branch} = fx;

// ---- 1. two concurrent landers serialize; the waiter is told its position ------------------------
async function serialization() {
  const first = lander(['acquire', '--branch', 'change/serial-one', '--owner', SESSION, '--wait-seconds', '60']);
  const firstOut = await waitFor(first, /GRANTED/, 'the first lander to be granted');
  const firstId = rowIdOf(firstOut);
  check('a lander is granted the canonical checkout', /GRANTED/.test(firstOut), firstOut);

  const second = lander(['acquire', '--branch', 'change/serial-two', '--owner', SESSION, '--wait-timeout', '60']);
  const position = await waitFor(second, /waiting: position 1 of 2/, 'the second lander to report its position');
  check('the second lander reports its position and the holder',
    /position 1 of 2/.test(position) && /holder #\d+/.test(position), position);
  check('the second lander names the current holder\'s branch', /change\/serial-one/.test(position), position);

  const state = qJson(['status']);
  check('status names the holder', state.holder && state.holder.branch === 'change/serial-one', JSON.stringify(state.holder));
  check('status reports the waiting lander at position 1',
    state.waiting.length === 1 && state.waiting[0].position === 1 && state.waiting[0].branch === 'change/serial-two',
    JSON.stringify(state.waiting));
  check('the second lander has not been granted while the first holds', !/GRANTED/.test(second.out), second.out);

  release(firstId);
  const granted = await waitFor(second, /GRANTED/, 'the lease to be handed over in order');
  check('the lease is handed to the waiting lander in order', /change\/serial-two/.test(granted), granted);
  check('the handover names the wait', /after waiting \d+s/.test(granted), granted);
  const secondId = rowIdOf(granted);
  release(secondId);
  await second.ended;
  await first.ended;
  check('both landers ended cleanly', first.code === 0 && second.code === 0, `first=${first.code} second=${second.code}`);
}


// ---- 2. a dead holder is reclaimed, with a logged reason ----------------------------------------
async function deadHolder() {
  const doomed = lander(['acquire', '--branch', 'change/doomed', '--owner', SESSION, '--wait-seconds', '120']);
  const out = await waitFor(doomed, /GRANTED/, 'the doomed holder to be granted');
  const id = rowIdOf(out);
  doomed.kill('SIGKILL');
  await doomed.ended;
  const state = qJson(['status']);
  const reclaimed = state.reclaimed.find(entry => entry.id === id);
  check('a killed holder is reclaimed rather than blocking the queue', Boolean(reclaimed), JSON.stringify(state.reclaimed));
  check('the reclaim names the pid, the dead process and the free lease',
    /reclaimed after \d+s/.test(reclaimed.reason) && /pid \d+ is gone/.test(reclaimed.reason) && /lease .* not held/.test(reclaimed.reason),
    reclaimed.reason);
  const history = q(['history', '--limit', '20']);
  check('the reclaim is in the durable log, not only in the answer',
    /#\d+ reclaimed: reclaimed after \d+s: holder pid \d+ is gone, lease .* not held/.test(history.stdout), history.stdout);
  const holder = qJson(['status']).holder;
  check('the queue is free again after the reclaim', holder === null, JSON.stringify(holder));
}


// ---- 4. a dirty canonical checkout with no lease is refused, naming the files --------------------
function dirtyCanonical() {
  fs.writeFileSync(path.join(CANONICAL, 'docs', 'stray-edit.md'), '# edited in the wrong tree\n');
  const refused = q(['acquire', '--branch', 'change/anyone', '--owner', SESSION, '--no-wait']);
  check('an unleased dirty canonical checkout is refused', refused.status === 75, refused.stdout + refused.stderr);
  check('the refusal is named dirty_canonical and names the file',
    /dirty_canonical/.test(refused.stderr) && /docs\/stray-edit\.md/.test(refused.stderr), refused.stderr);
  const state = qJson(['status']);
  check('status flags the tree as dirty and lists the files',
    state.canonical_dirt.dirty === true && state.canonical_dirt.files.includes('docs/stray-edit.md'),
    JSON.stringify(state.canonical_dirt));
  // A ship carries no release (moved by "a ship publishes nothing", 30/11), so `status` has no release verdict and no
  // release_uncovered warning for one: a ship can no longer be STUCK on a publish. The release lane reports its own.
  check('status names the previous landing with no release in it',
    !state.previous_release || state.previous_release.release === null, JSON.stringify(state.previous_release));
  check('and raises no release_uncovered warning for a ship', (state.release_warnings || []).length === 0, JSON.stringify(state.release_warnings));
  fs.rmSync(path.join(CANONICAL, 'docs', 'stray-edit.md'));
  const clean = q(['acquire', '--branch', 'change/anyone', '--owner', SESSION, '--no-wait']);
  check('the same queue accepts the tree once it is clean', clean.status === 0 || /NOT granted/.test(clean.stdout), clean.stdout + clean.stderr);
}


// ---- 5. the owner is a harness session, proven against the ledger -------------------------------
function ownerIdentity() {
  const directory = q(['acquire', '--branch', 'change/x', '--owner', 'wt-queue', '--no-wait']);
  check('a directory name is refused as an owner', directory.status === 75 && /owner_not_a_session_id/.test(directory.stderr), directory.stderr);
  const guess = q(['acquire', '--branch', 'change/x', '--owner', 'deadbeef', '--no-wait']);
  check('a scratch-directory-shaped id is refused', guess.status === 75 && /owner_not_a_session_id/.test(guess.stderr), guess.stderr);
  const unknown = q(['acquire', '--branch', 'change/x', '--owner', OTHER, '--no-wait']);
  check('a uuid the harness does not know is refused', unknown.status === 75 && /owner_unknown_to_harness/.test(unknown.stderr), unknown.stderr);
  const known = q(['acquire', '--branch', 'change/known-owner', '--owner', SESSION, '--no-wait']);
  check('a live session id from the ledger is accepted, with its provenance',
    /ledger-live-session/.test(known.stdout) && /NOT granted/.test(known.stdout), known.stdout + known.stderr);
  const fromEnv = q(['acquire', '--branch', 'change/env-owner', '--no-wait'], {env: {WASM_AGENT_SESSION_ID: SESSION}});
  check('the harness marker wins when it is in the environment', /\(harness-env\)/.test(fromEnv.stdout), fromEnv.stdout);
  const mismatch = q(['acquire', '--branch', 'change/env-owner', '--owner', OTHER, '--no-wait'], {env: {WASM_AGENT_SESSION_ID: SESSION}});
  check('an owner that contradicts the harness marker is refused', /owner_mismatch/.test(mismatch.stderr), mismatch.stderr);
}


await fx.run(async () => {
  fixture();
  await serialization();
  await deadHolder();
  dirtyCanonical();
  ownerIdentity();
});
