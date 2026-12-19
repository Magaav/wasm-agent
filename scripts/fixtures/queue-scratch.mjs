// Only the two fixed-input, non-durability queue tests. Never redirect TMPDIR or a caller's journal.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {openJournal} from '../lib/queue/journal.mjs';

const shm = '/dev/shm';
const MiB = 1024 * 1024;

// One exclusive slot per fixture per uid bounds parallel runs and crash debris. A busy or
// abandoned slot costs speed only: never adopt or remove anything another run left behind.
export function allocateScratch(name, {io = fs, platform = process.platform,
  enabled = process.env.WA_QUEUE_RAM_SCRATCH !== '0', free = os.freemem, uid = process.getuid} = {}) {
  if (!['land-free-requeue', 'queue-rework'].includes(name)) throw new Error('unknown queue fixture');
  const prefix = `wa-${name}-`;
  if (enabled && platform === 'linux') {
    try {
      const dir = io.lstatSync(shm);
      const space = io.statfsSync(shm);
      if (dir.isDirectory() && dir.uid === 0 && (dir.mode & 0o1000) && io.realpathSync(shm) === shm &&
          space.type === 0x01021994 /* TMPFS_MAGIC */ && space.bavail * space.bsize >= 64 * MiB &&
          space.ffree >= 256 && free() >= 256 * MiB) {
        const root = path.join(shm, prefix + uid());
        io.mkdirSync(root, {mode: 0o700}); // atomic, non-recursive; EEXIST includes symlinks
        return root;
      }
    } catch { /* unsupported, inaccessible or occupied: use the original fixture location */ }
  }
  return io.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), prefix));
}

export function queueFixture(name) {
  const root = allocateScratch(name);
  process.once('exit', () => fs.rmSync(root, {recursive: true, force: true}));
  const db = openJournal(path.join(root, 'journal.db'));
  // Bound the only growing payload (256 pages = 1 MiB with SQLite's default page size).
  // These scripted runs have one connection and no long-lived readers pinning the WAL.
  db.exec('PRAGMA max_page_count=256; PRAGMA wal_autocheckpoint=64;');
  return {root, db};
}
