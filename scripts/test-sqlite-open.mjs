#!/usr/bin/env node
// Every sqlite handle of the queue and the factory opens through scripts/lib/sqlite-open.mjs (Fable 01/12: two lander
// deaths on "database is locked"). A lint over those files, and the helper's own behaviour under a real lock.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawn} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {openDb, busyOnce, BusyError, isBusy} from './lib/sqlite-open.mjs';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
let failed = 0, n = 0;
const check = (ok, what, detail = '') => { n++; if (ok) console.log(`ok - ${what}`); else { failed++; console.log(`FAIL ${what} ${detail}`); } };

// The queue and factory scripts that open sqlite: every one opens it only through the helper. (Only the files that do;
// naming a file here makes this check its carrier in required-rows - 01/12, the door named deploy-gate.mjs's chain.)
const FILES = ['scripts/gate-lane.mjs', 'scripts/lib/landing-queue.mjs', 'scripts/lib/sqlite-lease.mjs'];
const direct = FILES.filter(f => fs.existsSync(path.join(ROOT, f)))
  .flatMap(f => fs.readFileSync(path.join(ROOT, f), 'utf8').split('\n').map((l, i) => [f, i + 1, l]))
  .filter(([, , l]) => /new DatabaseSync\(/.test(l));
check(direct.length === 0, 'no queue or factory script opens sqlite outside scripts/lib/sqlite-open.mjs', direct.map(([f, i]) => `${f}:${i}`).join(' '));

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'sqlite-open-'));
const file = path.join(dir, 't.sqlite');
{ const d = openDb(file, {wal: true}); d.exec('CREATE TABLE t(x)'); d.close(); }
{ const d = openDb(file); check(d.prepare('PRAGMA busy_timeout').get().timeout === 10000, 'a handle opens with a busy timeout'); d.close(); }
// A lock holder in another process. It has its own busy timeout (it is the fixture, not the subject: 01/12 a holder
// without one lost the race at a loaded door and the test waited forever for its 'held'); if it dies, the check says so.
const holdFor = (ms) => {
  const p = spawn(process.execPath, ['-e', `const {DatabaseSync}=require('node:sqlite');const d=new DatabaseSync(${JSON.stringify(file)});d.exec('PRAGMA busy_timeout=10000');d.exec('BEGIN IMMEDIATE');console.log('held');setTimeout(()=>{try{d.exec('ROLLBACK')}catch{};process.exit(0)},${ms})`], {stdio: ['ignore', 'pipe', 'inherit']});
  const held = new Promise(r => { p.stdout.once('data', () => r(true)); p.once('exit', () => r(false)); });
  return {p, held};
};
// Another process holds the write lock for 1.5 s: a handle with the timeout waits it out instead of dying.
const holder = holdFor(1500);
check(await holder.held, 'the 1.5 s lock holder took its lock');
let wrote = false;
try { openDb(file, {busyMs: 10000}).exec('INSERT INTO t VALUES (1)'); wrote = true; } catch (e) { wrote = String(e.message); }
check(wrote === true, 'a write waits out another process\'s 1.5 s lock', String(wrote));
// A lock that outlives the timeout and the retry is a named BusyError (db_busy), not a raw crash.
const long = holdFor(8000);
check(await long.held, 'the 8 s lock holder took its lock');
let err = null;
try { busyOnce(() => openDb(file, {busyMs: 200}).exec('INSERT INTO t VALUES (2)'), 'the fixture db', {retryMs: 200}); } catch (e) { err = e; }
long.p.kill('SIGKILL');
check(err instanceof BusyError && err.code === 'db_busy' && /the fixture db stayed busy/.test(err.message), 'a busy past the timeout and one retry is a named db_busy', String(err && err.message));
check(isBusy(new Error('database is locked')) && !isBusy(new Error('no such table')), 'isBusy names a busy and nothing else');
fs.rmSync(dir, {recursive: true, force: true});
console.log(`sqlite-open: ${n} checks, ${failed} failed`);
process.exit(failed ? 1 : 0);
