#!/usr/bin/env node
// THE DOOR HAS SLOTS (scripts/lib/door-slots.mjs; Fable 01/12): two landers' door proofs run at once, a third waits and
// is told who holds which slot and for how long, door_busy names them, and a released slot is taken again.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const {takeDoorSlotSync, releaseDoorSlot, doorSlotName, doorSlotHolders} = await import(path.join(ROOT, 'scripts/lib/door-slots.mjs'));
let failed = 0, passed = 0;
const check = (ok, name, detail = '') => { if (ok) { passed++; console.log('ok   ' + name); } else { failed++; console.log('FAIL ' + name + (detail ? '\n     ' + detail : '')); } };

const items = fs.mkdtempSync(path.join(os.tmpdir(), 'door-slots-'));
try {
  delete process.env.WA_DOOR_SLOTS;
  check(doorSlotName(1) === 'door-proof-tree' && doorSlotName(2) === 'door-proof-tree-2', 'slot 1 keeps the warm door-proof-tree; slot 2 is door-proof-tree-2');
  const said = [];
  const a = takeDoorSlotSync(items, 'land/a', {say: l => said.push(l)});
  const b = takeDoorSlotSync(items, 'land/b', {say: l => said.push(l)});
  check(a.slot === 1 && b.slot === 2, 'two landers take two slots at once (default WA_DOOR_SLOTS=2)', JSON.stringify([a.slot, b.slot]));
  check(said.length === 0, 'neither of them waited', said.join(' | '));
  const holders = doorSlotHolders(items);
  check(holders.length === 2 && /^slot 1: land\/a \(pid \d+, \d+ s\)$/.test(holders[0]) && /^slot 2: land\/b /.test(holders[1]), 'the holders are named per slot, with pid and seconds', JSON.stringify(holders));

  // A THIRD, in its own process (a real lease is per process): it waits, says who holds what, then door_busy names them.
  const third = spawnSync(process.execPath, ['--input-type=module', '-e', `
    const {takeDoorSlotSync} = await import(${JSON.stringify(path.join(ROOT, 'scripts/lib/door-slots.mjs'))});
    try { takeDoorSlotSync(${JSON.stringify(items)}, 'land/c', {deadlineS: 3, say: l => console.log('SAY ' + l)}); console.log('TOOK'); }
    catch (e) { console.log('ERR ' + e.code + ' ' + e.message); }`], {encoding: 'utf8', timeout: 30000});
  const out = third.stdout + third.stderr;
  check(/SAY the door proof slots \(2\): all held - slot 1: land\/a \(pid \d+, \d+ s\); slot 2: land\/b /.test(out), 'a third lander is told who holds which slot and for how long', out);
  check(/ERR door_busy door_busy: all 2 door proof slots stayed held for 3s \(slot 1: land\/a .*slot 2: land\/b /.test(out) && !/TOOK/.test(out), 'and door_busy names the holders; it never takes a held slot', out);

  releaseDoorSlot(a);
  check(doorSlotHolders(items).length === 1, 'a released slot names no holder');
  const c = takeDoorSlotSync(items, 'land/c');
  check(c.slot === 1, 'and the released slot is taken again', String(c.slot));
  releaseDoorSlot(b); releaseDoorSlot(c);

  process.env.WA_DOOR_SLOTS = '1';
  const one = takeDoorSlotSync(items, 'land/one');
  const busy = spawnSync(process.execPath, ['--input-type=module', '-e', `
    process.env.WA_DOOR_SLOTS = '1';
    const {takeDoorSlotSync} = await import(${JSON.stringify(path.join(ROOT, 'scripts/lib/door-slots.mjs'))});
    try { takeDoorSlotSync(${JSON.stringify(items)}, 'land/two', {deadlineS: 0}); console.log('TOOK'); } catch (e) { console.log('ERR ' + e.code); }`], {encoding: 'utf8', timeout: 30000});
  check(one.slot === 1 && /ERR door_busy/.test(busy.stdout), 'WA_DOOR_SLOTS=1 is one door, as before', busy.stdout + busy.stderr);
  releaseDoorSlot(one);
} finally { fs.rmSync(items, {recursive: true, force: true}); }

console.log(failed ? `door-slots: ${failed} failed, ${passed} passed` : `door-slots ok (${passed} checks)`);
process.exit(failed ? 1 : 0);
