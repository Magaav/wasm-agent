#!/usr/bin/env node
// EVERY LOCK THE FACTORY TAKES IS IN scripts/factory-locks.tsv (Fable 01/12: seven single-holder resources were found
// one collision at a time). A line in a factory script that takes a lock (flock, holdLease, tryLease, waitLeaseSync,
// holdReuseLock, an exec of a *lock file) must carry the token of a row for its file; a row whose token is gone is
// stale. And the rule for all of them: nothing under low-priority.sh shares a single-holder lock with the lease path.
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
let n = 0, failed = 0;
const check = (ok, what, detail = '') => { n++; if (ok) console.log('ok - ' + what); else { failed++; console.log('FAIL ' + what + (detail ? ': ' + detail : '')); } };
const [head, ...rows] = fs.readFileSync(path.join(ROOT, 'scripts/factory-locks.tsv'), 'utf8').trim().split('\n').map(l => l.split('\t'));
check(head.join(',') === 'name,file,token,path,takers,longest_hold_s,rule', 'the table has its columns', head.join(','));
check(rows.every(r => r.length === 7 && r.every(c => c !== '')), 'every row fills every column', rows.filter(r => r.length !== 7).map(r => r[0]).join(' '));
const RULE = /^(lease-only|low-only|split: |shared|whole-suite runs only|single-run|per-tree|per-mission|per-run)/;
check(rows.every(r => RULE.test(r[6])), 'every row names its rule', rows.filter(r => !RULE.test(r[6])).map(r => r[0] + ': ' + r[6]).join('; '));
const TAKES = /(\bflock\s+(-[a-z]+\s+)*("|\$|[0-9]|-w|-o|-n)|holdLease\(|tryLease\(|waitLeaseSync\(|holdReuseLock\(|\bexec [0-9]>>?"?[^ ]*lock)/;
const SKIP = /command -v flock|export function|^\s*(#|\/\/|\*)/;
const files = [];
const walk = d => { for (const e of fs.readdirSync(path.join(ROOT, d), {withFileTypes: true})) {
  const p = path.join(d, e.name);
  if (e.isDirectory()) { if (!/node_modules|termux/.test(p)) walk(p); }
  else if (/\.(sh|mjs|cjs)$/.test(e.name) && !/(^|\/)test-/.test(e.name) && !/no-progress-watchdog\.sh$|lock-wait\.sh$/.test(p)) files.push(p);
} };
walk('scripts'); walk('factory');
const unlisted = [];
for (const f of files) {
  const mine = rows.filter(r => r[1] === f).map(r => r[2]);
  fs.readFileSync(path.join(ROOT, f), 'utf8').split('\n').forEach((line, i) => {
    if (!TAKES.test(line) || SKIP.test(line)) return;
    if (!mine.some(t => line.includes(t))) unlisted.push(f + ':' + (i + 1) + ': ' + line.trim().slice(0, 100));
  });
}
check(unlisted.length === 0, 'every lock a factory script takes is in scripts/factory-locks.tsv', '\n  ' + unlisted.join('\n  '));
const stale = rows.filter(r => !fs.existsSync(path.join(ROOT, r[1])) || !fs.readFileSync(path.join(ROOT, r[1]), 'utf8').includes(r[2]));
check(stale.length === 0, 'no row names a lock its file no longer takes', stale.map(r => r[0] + ' ' + r[1] + ' ' + r[2]).join('; '));
// The rule: what runs under low-priority.sh never queues on a lease-only lock or a split lock's lease half.
const low = fs.readFileSync(path.join(ROOT, 'scripts/lib/low-priority.sh'), 'utf8');
check(/WA_BUILD_HOST_LOCK_HELD=1/.test(low), 'low-priority.sh never queues on the node build lock (build-host is lease-only)');
check(/WA_COMPONENT_BUILD_ROOT=.*-background/.test(low), 'low-priority.sh builds components in the -background root (component-src is split)');
check(/WA_SHIP_BASE_NAME=.*ship-base-background/.test(low), 'low-priority.sh confirms reds in ship-base-background (ship-base is split)');
check(/refused\(narrow_under_suite_lock\)/.test(fs.readFileSync(path.join(ROOT, 'scripts/ship-check.sh'), 'utf8')), 'a narrow ship-check refuses to run under the suite lock (suite: whole-suite runs only)');
{ // the real block from ship-check.sh, under a real flock on a scratch .suite.lock
  const {spawnSync} = await import('node:child_process');
  const os = await import('node:os');
  const d = fs.mkdtempSync(path.join(os.tmpdir(), 'factory-locks-'));
  const sc = fs.readFileSync(path.join(ROOT, 'scripts/ship-check.sh'), 'utf8');
  const body = sc.slice(sc.indexOf('# A NARROW PLAN NEVER WAITS'), sc.indexOf('\nfi\n', sc.indexOf('# A NARROW PLAN NEVER WAITS')) + 4);
  for (const full of [0, 1]) fs.writeFileSync(path.join(d, 'p' + full + '.sh'), 'say(){ echo "$*"; }\nfull=' + full + '\n' + body + 'echo ran\n');
  const run = (args) => spawnSync(args[0], args.slice(1), {encoding: 'utf8'});
  const under = run(['flock', '-o', path.join(d, '.suite.lock'), 'bash', path.join(d, 'p0.sh')]);
  check(under.status === 2 && /narrow_under_suite_lock/.test(under.stdout), 'a narrow plan under flock on the suite lock is refused by name', under.stdout);
  const plain = run(['bash', path.join(d, 'p0.sh')]);
  check(plain.status === 0 && /ran/.test(plain.stdout), 'a narrow plan without the lock runs', plain.stdout);
  fs.mkdirSync(path.join(d, 'scripts')); fs.writeFileSync(path.join(d, 'scripts/fast.sh'), 'bash ' + JSON.stringify(path.join(d, 'p0.sh')) + '\n');
  const row = run(['flock', '-o', path.join(d, '.suite.lock'), 'bash', path.join(d, 'scripts/fast.sh')]);
  check(row.status === 0 && /ran/.test(row.stdout), 'a narrow plan run as a row of a whole-suite run under the lock runs (the lock is that run\'s)', row.stdout);
  const whole = run(['flock', '-o', path.join(d, '.suite.lock'), 'bash', path.join(d, 'p1.sh')]);
  check(whole.status === 0 && /ran/.test(whole.stdout), 'a whole-suite run under the suite lock runs', whole.stdout);
  fs.rmSync(d, {recursive: true, force: true});
}
console.log('factory-locks: ' + n + ' checks, ' + failed + ' failed (' + rows.length + ' rows)');
process.exit(failed ? 1 : 0);
