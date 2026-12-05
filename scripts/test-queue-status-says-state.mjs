// `wa` -- THE STATUS LINE NAMES THE STATE (05/12): two requests sat in needs_review for half an hour while
// status showed them as queued, and the runner was blamed for not taking them. A summary that omits the state
// manufactures theories; this asks the command a person actually runs.
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {openJournal, submit, transition} from './lib/queue/journal.mjs';

const home = fs.mkdtempSync(path.join(os.tmpdir(), 'qstatus-'));
const dbFile = path.join(home, 'queue.db');
const db = openJournal(dbFile);
const waiting = submit(db, {branch: 'change/waiting', sha: 'a'.repeat(40), mission: 'w', note: 'owner:s'});
transition(db, waiting.id, 'needs_review', 'policy_refused', 'scripts/deploy.sh (installs the node)');
const ready = submit(db, {branch: 'change/ready', sha: 'b'.repeat(40), mission: 'r', note: 'owner:s'});
db.close();

const out = spawnSync(process.execPath, [path.join(process.cwd(), 'scripts/queue.mjs'), 'status', '--db', dbFile],
  {encoding: 'utf8'}).stdout || '';
let checks = 0;
const ok = (value, label) => { checks += 1; if (!value) { console.error('FAIL ' + label + '\n' + out); process.exit(1); } };
ok(/needs_review/.test(out), 'a request waiting on review says so by name');
ok(/WAITING ON REVIEW: node scripts\/queue\.mjs approve/.test(out), 'and names the one command that ends the wait');
ok(/change\/ready@bbbbbbbbbbbb.*queued/.test(out), 'a request the lane will take says queued');
ok(!/change\/waiting@aaaaaaaaaaaa.*queued \(the lane takes it\)/.test(out), 'and a review wait is never described as queued');
fs.rmSync(home, {recursive: true, force: true});
console.log('ok test-queue-status-says-state: ' + checks + ' checks');

