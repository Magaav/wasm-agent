#!/usr/bin/env node
// Real scratch journal, lane authority and audit. No service, model, git, or operator home.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {DatabaseSync} from 'node:sqlite';
import {openJournal, submit, show, verdict} from './lib/queue/journal.mjs';
import {auditPath, reopenRejected} from './lib/lane-lease.mjs';
import {tellOwner} from './q-runner.mjs';

const home = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-lane-verdict-'));
const ledger = process.env.WASM_AGENT_DB = path.join(home, 'memory.db');
const memory = new DatabaseSync(ledger);
const db = openJournal(path.join(home, 'journal.db'));
const owner = '93460000-0000-4000-8000-000000000205';
const child = '93460000-0000-4000-8000-000000000206';
try {
  memory.exec(`CREATE TABLE sessions(id PRIMARY KEY, user_id, node_id, objective, parent_session_id);
    INSERT INTO sessions VALUES('${owner}','master','','coordinator',NULL),('${child}','master','','chat','${owner}');
    CREATE TABLE self_wake_pauses(session_id);`);
  const sha = 'a'.repeat(40), main = 'b'.repeat(40);
  function request(branch, note) {
    const {id} = submit(db, {branch, sha, note});
    verdict(db, id, {verdict:'rejected', cause:'owner_ended'});
    return show(db, id).request;
  }
  const row = request('change/x', `owner:${owner}`);
  const calls = [];
  let legacy = false, error, response;
  const spawnSync = (bin, argv) => {
    calls.push(argv);
    if (argv.length === 4) return {status:2, stdout:'wa session note <id> "<text>" [--by <entity>] [--label <word>] '
      + (legacy ? '| wa session handover' : '[--wake --key <key>]')};
    if (legacy) return {status:0};
    return error || {status:0, stdout:JSON.stringify({ok:true, id:17, session_id:owner, source:`cli-note:${argv[4]}`,
      deduplicated:false, quiet:false, ...response})};
  };
  const tell = (request=row) => tellOwner(db, request, {home, spawnSync});
  assert(!tell({...row, note:`owner:${child}`}).sent);
  assert(!tell({...row, sha:main}).sent);
  assert(!tell(request('change/y', `owner:${child}`)).sent);
  assert(!tell(request('change/z', `user text owner:${owner}`)).sent);
  assert.equal(calls.length, 0);
  const first = tell();
  assert.equal(first.item, 17);
  assert.equal(first.authority, 'role');
  assert.equal(first.source, `cli-note:${first.key}`);
  assert.deepEqual(calls[0], ['session','note','--db',ledger]);
  assert.deepEqual(calls[1], ['session','note','--wake','--key',first.key,'--json','--by','wa-land-lane','--label','Landing',owner,'--',
    `lane: #1 change/x@${sha} rejected (owner_ended); wa factory land change/x says why; the lane goes on`, '--db',ledger]);
  response = {deduplicated:true};
  const duplicate = tell();
  assert(duplicate.sent && duplicate.deduplicated && duplicate.key === first.key);
  assert.deepEqual(calls[1], calls[3]);
  assert(reopenRejected(db, row.id, {why:'owner check regression', home}).ok);
  verdict(db, row.id, {verdict:'landed', mainSha:main});
  response = {};
  const second = tell();
  assert(second.sent && second.key !== first.key);
  assert.equal(calls.at(-1).at(-3), `lane: #1 change/x@${sha} landed on main (${main})`);
  for (response of [{session_id:child}, {source:'wrong'}, {quiet:true}, {id:0}]) assert(!tell().sent);
  for (error of [{status:0,stdout:'ok'}, {status:2,stdout:'{"error":"denied"}'}, {error:new Error('timeout')}]) assert(!tell().sent);
  assert(calls.every(args => args[0] !== 'steer'));
  legacy = true;
  assert.equal(tell().via, 'legacy-steer');
  assert.equal(calls.at(-1)[0], 'steer');
  memory.prepare('INSERT INTO self_wake_pauses VALUES(?)').run(owner);
  assert(!tell().sent);
  memory.exec("DELETE FROM self_wake_pauses; UPDATE sessions SET user_id='guest'");
  assert(!tell().sent);
  assert.equal(calls.filter(args => args[0] === 'steer').length, 1);
  const log = fs.readFileSync(auditPath(home), 'utf8').trim().split('\n').map(JSON.parse);
  assert(log.some(ev => ev.event === 'owner_notified' && ev.sent && ev.source === first.source && ev.item === 17 && ev.deduplicated));
  assert(log.some(ev => ev.owner === child && !ev.sent && ev.why === 'not_top_level'));
  console.log('lane-verdict ok');
} finally {
  db.close(); memory.close();
  fs.rmSync(home, {recursive:true, force:true});
}
