import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {readFileSync} from 'node:fs';
import {fileURLToPath} from 'node:url';
import {validate} from '../scripts/tui-evidence.mjs';

// Synthetic parser controls only. Never emit a filled sheet or read reviewer input.
const auto = ['wa-term', 'omni_reference', 'streaming_paste', 'omni-terminal', 'chromium'];
const physical = ['windows-terminal', 'android-termux', 'macos-terminal',
  'ios-safari', 'web-browser', 'linux-foot'];
const keys = [...auto.map(name => `auto ${name}`), ...physical.map(name => `physical ${name}`)];
const doc = readFileSync(new URL('../docs/TUI-ACCEPTANCE.md', import.meta.url), 'utf8');
const blank = doc.match(/```text\r?\n([\s\S]*?)\r?\n```/)[1].replaceAll('\r\n', '\n');
assert.deepEqual(blank.split('\n'), keys.map(key =>
  key + (key.startsWith('auto ') ? ' skip' : ' skip skip skip')));
assert.deepEqual(validate(blank), keys.map(key => `skipped: ${key}`));
assert.deepEqual(validate(''), keys.map(key => `missing: ${key}`));

const rows = blank.replaceAll('skip', 'pass').split('\n');
assert.deepEqual(validate(rows.join('\r\n')), []);
const automatedOnly = rows.slice(0, auto.length).join('\n');
assert.deepEqual(validate(automatedOnly), physical.map(name => `missing: physical ${name}`));
for (const [i, key] of keys.entries()) {
  const sheet = row => rows.map((line, n) => n === i ? row : line).join('\n');
  assert.deepEqual(validate(sheet('')), [`missing: ${key}`]);
  const fields = rows[i].split(' ');
  for (let j = 2; j < fields.length; j++) {
    const result = token => validate(sheet(fields.map((value, n) => n === j ? token : value).join(' ')));
    assert.deepEqual(result('skip'), [`skipped: ${key}`]);
    assert.deepEqual(result('fail'), [`failed: ${key}`]);
    assert.match(result('simulated')[0], /invalid/);
  }
}
const complete = rows.join('\n');
for (const kind of ['simulator', 'simulated', 'auto', 'emulator', 'pty', 'vm', 'headless']) {
  assert.match(validate(complete.replace('physical', kind))[0], /invalid/);
}
for (const bad of ['pass', 'pass  pass pass', 'pass pass pass extra']) {
  assert.match(validate(complete.replace('pass pass pass', bad))[0], /invalid/);
}
assert.match(validate(complete.replace('ios-safari', 'web-browser'))[0], /duplicate/);
assert.deepEqual(validate(complete + '\nprivate'), [`invalid or duplicate row ${rows.length + 1}`]);

// Also exercise the review command's exit status, not just the imported parser.
const cli = fileURLToPath(new URL('../scripts/tui-evidence.mjs', import.meta.url));
for (const input of [blank, automatedOnly]) {
  const run = spawnSync(process.execPath, [cli], {input, encoding: 'utf8'});
  assert.equal(run.status, 1);
  assert.equal(run.stdout, '');
  assert.match(run.stderr, /(?:missing|skipped): physical windows-terminal/);
}
console.log('TUI evidence controls ok (synthetic only; no device results)');
