// A row red in the pool and green alone is FLAKY, not a failure the landing judge counts (29/11, landing
// reliability step 3). scripts/lib/landing-baseline.mjs parses fast.sh's output.
import assert from 'node:assert/strict';
import * as baseline from './lib/landing-baseline.mjs';
const call = (text, exitCode) => baseline.parseCheckLog(text, {exitCode});
const flakyOut = [
  'FAIL esc-stops-pty (exit 1): FAIL - headers: Esc gives back a usable prompt at once',
  'FLAKY esc-stops-pty: red in the pool, green run alone - counted as passed; the red log: /x/check-esc-stops-pty.first.log',
  'fast path ok (592 checks, 0 skipped, 600s)',
].join('\n');
const a = call(flakyOut, 0);
assert.equal(a.verdict, 'ok', JSON.stringify(a));
assert.equal(a.failures.length, 0, JSON.stringify(a.failures));
const redOut = [
  'FAIL esc-stops-pty (exit 1): FAIL - headers',
  'fast: esc-stops-pty is red again alone - it stays red',
  'fast path FAILED (1 of 592 checks, 0 skipped, 600s)',
].join('\n');
const b = call(redOut, 1);
assert.equal(b.verdict, 'failed');
assert.equal(b.failures[0].name, 'esc-stops-pty');
console.log('landing flaky ok (4 checks)');
