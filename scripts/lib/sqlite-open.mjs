// EVERY SQLITE HANDLE OF THE QUEUE AND THE FACTORY OPENS HERE (Fable 01/12: the second lander death on "database is
// locked" - #237 on a lease file, revert-fast-lane on a busy file at 09:09). A handle without a busy timeout dies on
// the first instant another process writes; this helper sets one on every handle, WAL where the file is the caller's
// own, and busyOnce() turns a busy that outlives its timeout into one retry and then a NAMED error, never a crash.
// scripts/test-sqlite-open.mjs refuses a direct `new DatabaseSync(` in the queue and factory scripts.
import {DatabaseSync} from 'node:sqlite';

export function openDb(file, {readOnly = false, busyMs = 10000, wal = false} = {}) {
  const db = new DatabaseSync(file, readOnly ? {readOnly: true} : {});
  db.exec(`PRAGMA busy_timeout=${Math.max(0, Number(busyMs) || 0)}`);
  if (wal && !readOnly) db.exec('PRAGMA journal_mode=WAL');
  return db;
}

export const isBusy = error => /database is locked|database table is locked|SQLITE_BUSY|SQLITE_LOCKED/i.test(String(error && (error.message || error)));

export class BusyError extends Error {
  constructor(what, cause) {
    super(`db_busy: ${what} stayed busy past its timeout, and once more after a retry (${String(cause && cause.message || cause)}). Nothing was decided; run the command again.`);
    this.code = 'db_busy'; this.exit = 75;
  }
}

const pause = ms => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);

// fn() once; a busy error waits retryMs and tries once more; a second busy is a BusyError naming what was busy.
export function busyOnce(fn, what, {retryMs = 1000} = {}) {
  try { return fn(); } catch (error) {
    if (!isBusy(error)) throw error;
    pause(retryMs);
    try { return fn(); } catch (again) { if (!isBusy(again)) throw again; throw new BusyError(what, again); }
  }
}
