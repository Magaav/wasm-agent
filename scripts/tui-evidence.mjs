#!/usr/bin/env node
// Offline checklist only. See docs/TUI-ACCEPTANCE.md for the observation contract.
import {readFileSync} from 'node:fs';
import {pathToFileURL} from 'node:url';

const required = [
  'auto wa-term', 'auto omni_reference', 'auto streaming_paste',
  'auto omni-terminal', 'auto chromium',
  'physical windows-terminal', 'physical android-termux', 'physical macos-terminal',
  'physical ios-safari', 'physical web-browser', 'physical linux-foot',
];

export function validate(text) {
  const remaining = new Set(required);
  const gaps = [];
  for (const [i, line] of text.split(/\r?\n/).entries()) {
    if (!line) continue;
    const [kind, surface, ...results] = line.split(' ');
    const key = `${kind} ${surface}`;
    if (!remaining.delete(key) || results.length !== (kind === 'auto' ? 1 : 3) ||
        results.some(r => !['pass', 'fail', 'skip'].includes(r))) {
      return [`invalid or duplicate row ${i + 1}`]; // Don't echo untrusted input.
    }
    if (results.includes('fail')) gaps.push(`failed: ${key}`);
    else if (results.includes('skip')) gaps.push(`skipped: ${key}`);
  }
  return gaps.concat([...remaining].map(key => `missing: ${key}`));
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const gaps = validate(readFileSync(0, 'utf8'));
  if (gaps.length) {
    console.error(gaps.join('\n'));
    process.exitCode = 1;
  } else console.log('Checklist complete (self-reported, not hardware verification)');
}
