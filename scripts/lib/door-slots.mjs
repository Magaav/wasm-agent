// THE DOOR HAS SLOTS (Fable 01/12 18:58Z). One door proof tree was the measured bottleneck: a narrow landing-path
// proof held it ~60 min (32 waiting behind the previous holder, then its own plan at nice 19 under load), two other
// landers gave up at 3600 s (door_busy), and the lease sat idle. WA_DOOR_SLOTS proofs (default 2) run at once, each in
// its own tree (named like the off-lease slots: slot 1 keeps the warm door-proof-tree, slot N is door-proof-tree-N) and
// its own base tree (ship-base-door-<slot>, scripts/ship-check.sh). A waiter says who holds which slot and for how
// long, when it starts waiting and every 5 min, and door_busy names them. Holders are facts about live processes: a
// slot file names a holder only while its pid is alive. The proof itself runs under the no-progress watchdog:
// scripts/ship-check.sh wraps every fast.sh in scripts/no-progress-watchdog.sh.
import fs from 'node:fs';
import path from 'node:path';
import {releaseLease, tryLease} from './sqlite-lease.mjs';
import {QueueError} from './landing-queue.mjs';

const nowS = () => Math.floor(Date.now() / 1000);
export const doorSlots = () => Math.max(1, Number(process.env.WA_DOOR_SLOTS || 2) || 2);
export const doorSlotName = slot => (slot === 1 ? 'door-proof-tree' : `door-proof-tree-${slot}`);
const slotDir = items => path.join(items, 'door-slots');
const slotFile = (items, slot) => path.join(slotDir(items), `slot-${slot}.json`);

export function doorSlotHolders(items, count = doorSlots()) {
  const holders = [];
  for (let i = 1; i <= count; i++) {
    let fact = null;
    try { fact = JSON.parse(fs.readFileSync(slotFile(items, i), 'utf8')); } catch { continue; }
    const pid = Number(fact && fact.pid ? fact.pid : 0);
    let alive = false;
    try { if (pid > 0) { process.kill(pid, 0); alive = true; } } catch { alive = false; }
    if (!alive) continue;
    holders.push(`slot ${i}: ${fact.branch || 'unknown'} (pid ${pid}, ${Math.max(0, nowS() - Number(fact.since || nowS()))} s)`);
  }
  return holders;
}

// Take a free slot, or wait for one (bounded: door_busy after deadlineS). say() prints the waiter's line.
export function takeDoorSlotSync(items, branch, {deadlineS = 3600, spareOnly = false, say = () => {}, sayEveryS = 300} = {}) {
  const count = doorSlots();
  // A LEASE NEEDS ITS DIRECTORY (a missing one makes every tryLease answer 'held').
  fs.mkdirSync(path.join(items, 'leases'), {recursive: true});
  fs.mkdirSync(slotDir(items), {recursive: true});
  const until = Date.now() + deadlineS * 1000;
  let saidAt = 0;
  for (;;) {
    for (let i = spareOnly ? 2 : 1; i <= count; i++) {
      const name = doorSlotName(i);
      const lease = tryLease(items, name);
      if (!lease) continue;
      fs.writeFileSync(slotFile(items, i), JSON.stringify({branch, pid: process.pid, since: nowS()}));
      return {slot: i, name, lease, items};
    }
    if (Date.now() >= until) {
      const h = doorSlotHolders(items, count);
      throw new QueueError(`door_busy: all ${count} door proof slots stayed held for ${deadlineS}s${h.length ? ` (${h.join('; ')})` : ''}; nothing was queued - run the land again`, 75, 'door_busy');
    }
    if (!saidAt || Date.now() - saidAt >= sayEveryS * 1000) {
      saidAt = Date.now();
      const h = doorSlotHolders(items, count);
      say(`the door proof slots (${count}): all held${h.length ? ` - ${h.join('; ')}` : ''}; waiting`);
    }
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 2000);
  }
}

export function releaseDoorSlot(slot) {
  if (!slot) return;
  try { fs.rmSync(slotFile(slot.items, slot.slot), {force: true}); } catch {}
  releaseLease(slot.name);
  try { slot.lease.close(); } catch {}
}
