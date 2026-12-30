import assert from 'node:assert/strict';
import {validate} from '../scripts/tui-evidence.mjs';

// Synthetic parser fixtures only; never submit as observations.
const auto = `auto wa-term pass
auto omni-terminal pass
auto chromium pass`;
const complete = `${auto}
physical windows-terminal pass pass pass
physical android-termux pass pass pass
physical macos-terminal pass pass pass
physical ios-safari pass pass pass
physical web-browser pass pass pass
physical linux-foot pass pass pass`;
assert.deepEqual(validate(complete.replaceAll('\n', '\r\n')), []);
assert.equal(validate(auto).length, 6);
assert.equal(validate('').length, 9);
for (const kind of ['simulator', 'auto', 'emulator', 'pty', 'vm', 'headless']) {
  assert.match(validate(complete.replace('physical', kind))[0], /invalid/);
}
for (const bad of ['pass skip pass', 'fail pass pass', 'pass', 'pass pass pass extra']) {
  assert.ok(validate(complete.replace('pass pass pass', bad)).length);
}
assert.match(validate(complete.replace('ios-safari', 'web-browser'))[0], /duplicate/);
assert.match(validate(complete.replace('chromium pass', 'chromium skip'))[0], /skipped/);
assert.deepEqual(validate(complete + '\nprivate'), ['invalid or duplicate row 10']);
console.log('TUI evidence fixtures passed');
