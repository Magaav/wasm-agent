#!/usr/bin/env node
// A STALE PROOF IS THE LANE WORKING, NOT FAILING (08/12).
//
// Measured: #88 landed, main moved, and #89 was rejected in the SAME SECOND with 'policy_refused' - the classifier's
// generic /refused/ pattern ran before any stale pattern, and rejectionStopsTheLane then stopped the lane and left
// every request behind it waiting for a person. One landing cost forty minutes of idle lane.
//
// The contract this row pins: a request whose PROOF was for an older main does not stop the lane (its owner
// re-requests and the door re-proves); a request refused for a reason a person must read still does.
import {rejectionStopsTheLane} from './lib/lane-lease.mjs';

let failed = 0;
const say = (line) => process.stdout.write(line + '\n');
const check = (ok, what) => { say((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) failed += 1; };

const stale = {cause: 'stale_sha', detail: 'the proof is for origin/main d7d90ea2e, main is f84166f67'};
check(rejectionStopsTheLane(stale).stop === false, 'a stale proof does not stop the lane (cause stale_sha)');

const mislabelled = {cause: 'policy_refused', detail: 'REFUSED: the proof is for origin/main d7d90ea2e44, main is f84166f67'};
check(rejectionStopsTheLane(mislabelled).stop === false, 'and a stale proof mislabelled as policy_refused does not either');

const moved = {cause: 'policy_refused', detail: 'TIP MOVED: change/x is not 42d93df1de6b - NOT landing'};
check(rejectionStopsTheLane(moved).stop === false, 'nor does a moved tip');

const realPolicy = {cause: 'policy_refused', detail: 'REFUSED: scripts/deploy.sh is a reviewed path and needs an approval'};
check(rejectionStopsTheLane(realPolicy).stop === true, 'a real policy refusal STILL stops the lane');

const conflict = {cause: 'conflict', detail: 'CONFLICT (content): Merge conflict in factory/module-map.json'};
check(rejectionStopsTheLane(conflict).stop === false, 'a conflict still does not stop it (the owner rebases)');

const red = {cause: 'own_rows_red', detail: 'own tests are red: scripts/test-x.sh'};
check(rejectionStopsTheLane(red).stop === false, 'a red branch is rejected but does not stop the lane (nothing was pushed; factory-root 15/12)');

say(failed ? 'queue-stale: ' + failed + ' check(s) failed' : 'queue-stale ok (6 checks)');
process.exit(failed ? 1 : 0);
