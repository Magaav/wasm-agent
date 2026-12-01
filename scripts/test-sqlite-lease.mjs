// The lease primitive (scripts/lib/sqlite-lease.mjs): a taker waits out another process's probe instead of dying on
// "database is locked" (01/12, #237's lander died that way when its turn came), and a held lease is still held.
//   node scripts/test-sqlite-lease.mjs
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawn} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {holdLease, releaseLease, leaseHeld, leaseFile} from './lib/sqlite-lease.mjs';

const lib = path.join(path.dirname(fileURLToPath(import.meta.url)), 'lib', 'sqlite-lease.mjs');
let checks = 0, failed = 0;
const check = (label, ok, detail = '') => { checks++; if (!ok) { failed++; console.log(`FAIL ${label} ${detail}`); } else console.log(`ok - ${label}`); };
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-lease-'));
fs.mkdirSync(path.join(dir, 'leases'));

// A child that holds the file EXCLUSIVE for 400 ms - what a probe does for an instant, stretched to be measurable.
function lockFor(uuid, ms) {
  const code = `import {DatabaseSync} from 'node:sqlite';
    const db = new DatabaseSync(${JSON.stringify(leaseFile(dir, uuid))}); db.exec('BEGIN EXCLUSIVE');
    process.stdout.write('locked\\n'); setTimeout(() => { db.exec('ROLLBACK'); db.close(); process.exit(0); }, ${ms});`;
  const child = spawn(process.execPath, ['--input-type=module', '-e', code], {stdio: ['ignore', 'pipe', 'inherit']});
  return new Promise(resolve => child.stdout.on('data', () => resolve(child)));
}

{
  const uuid = 'probe-race';
  fs.writeFileSync(leaseFile(dir, uuid), '');
  await lockFor(uuid, 400);
  let error = null;
  const t0 = Date.now();
  try { holdLease(dir, uuid); } catch (e) { error = e; }
  check('a taker waits out a probe instead of dying on "database is locked"', !error, String(error));
  check('...for about as long as the probe held it, not its whole bound', Date.now() - t0 < 4000, `${Date.now() - t0} ms`);
  // Seen from another process, the lease is now held.
  const seen = await new Promise(resolve => {
    const c = spawn(process.execPath, ['--input-type=module', '-e', `import {leaseHeld} from ${JSON.stringify(lib)}; process.stdout.write(String(leaseHeld(${JSON.stringify(dir)}, 'probe-race')));`], {stdio: ['ignore', 'pipe', 'inherit']});
    let out = ''; c.stdout.on('data', d => out += d); c.on('close', () => resolve(out));
  });
  check('...and once taken, another process sees it held', seen === 'true', seen);
  releaseLease(uuid);
  check('...and free after release', leaseHeld(dir, uuid) === false);
}
{
  // A bound is a bound: a lock that outlives busyMs still refuses, by SQLite's own error.
  const uuid = 'long-holder';
  fs.writeFileSync(leaseFile(dir, uuid), '');
  const child = await lockFor(uuid, 3000);
  let error = null;
  try { holdLease(dir, uuid, {busyMs: 200}); } catch (e) { error = e; }
  check('a lock held past the bound is still refused', error && /locked|busy/i.test(String(error.message)), String(error));
  child.kill();
}
fs.rmSync(dir, {recursive: true, force: true});
console.log(`sqlite lease: ${checks} checks, ${failed} failed`);
process.exit(failed ? 1 : 0);
