// A row red in the pool and green alone is FLAKY, not a failure the landing judge counts (29/11, landing
// reliability step 3). scripts/lib/landing-baseline.mjs parses fast.sh's output.
import assert from 'node:assert/strict';
import * as baseline from './lib/landing-baseline.mjs';
let checks = 0;
function checkResult(text, exitCode, verdict, names) {
  const result = baseline.parseCheckLog(text, {exitCode});
  assert.deepEqual({verdict: result.verdict, names: result.failures.map(f => f.name)}, {verdict, names});
  checks++;
  return result;
}
const flakyOut = [
  'FAIL esc-stops-pty (exit 1): FAIL - headers: Esc gives back a usable prompt at once',
  'FLAKY esc-stops-pty: red in the pool, green run alone - counted as passed; the red log: /x/check-esc-stops-pty.first.log',
  'fast path ok (592 checks, 0 skipped, 600s)',
].join('\n');
checkResult(flakyOut, 0, 'ok', []);
const redOut = [
  'FAIL esc-stops-pty (exit 1): FAIL - headers',
  'fast: esc-stops-pty is red again alone - it stays red',
  'fast path FAILED (1 of 592 checks, 0 skipped, 600s)',
].join('\n');
checkResult(redOut, 1, 'failed', ['esc-stops-pty']);

// A mixed run removes every flaky failure by exact name, but keeps the red row and the retry notes.
const retryNotes = ['esc-stops-pty', 'prompt-refresh'].map(name =>
  `FLAKY ${name}: red in the pool, green run alone - counted as passed; the red log: /x/check-${name}.first.log`);
const mixed = checkResult([
  'FAIL esc-stops-pty (exit 1): FAIL - headers',
  'FAIL prompt-refresh (exit 1): FAIL - refresh',
  'FAIL esc-stops-pty-timeout (exit 1): FAIL - timeout',
  ...retryNotes,
  'fast path FAILED (1 of 592 checks, 0 skipped, 600s)',
].join('\n'), 1, 'failed', ['esc-stops-pty-timeout']);
assert.deepEqual(mixed.environment_notes, retryNotes);
checks++;

console.log(`landing flaky ok (${checks} checks)`);
