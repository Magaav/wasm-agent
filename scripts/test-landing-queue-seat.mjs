#!/usr/bin/env node
// A MODEL-FREE OWNER SEAT (mission model-free-seat, 03/12): `landing-queue.mjs seat --owner orchestrator:<uuid>` is a
// plain process that holds the seat in the queue's own sqlite - pid, boot, a heartbeat it refreshes - and land and prove
// accept that owner as `seat-process` while it runs. No model turn, no ledger row. This row is its contract: a live seat
// is accepted (acquire, prove, land); a killed seat is refused owner_seat_ended; a seat whose heartbeat stopped is
// refused owner_seat_stale; a second seat for a uuid a live one holds is refused seat_held; a seat ended by a signal
// removes its row; a malformed seat refuses by name; and the session paths answer exactly as before.
//
// Row: `check landing-queue-seat node scripts/test-landing-queue-seat.mjs` (scripts/fast.sh). Its own fixture
// repository, ledger and home (scripts/lib/landing-queue-fixture.mjs), so it runs beside the other rows.
import fs from 'node:fs';
import path from 'node:path';
import {DatabaseSync} from 'node:sqlite';
import {createQueueFixture, detachUnderWaCli} from './lib/landing-queue-fixture.mjs';

await detachUnderWaCli(import.meta.url);
const fx = createQueueFixture({part: 'seat'});
const {WORK, CANONICAL, SESSION, OTHER, check, git, q, qJson, lander, waitFor, fixture, branch} = fx;
const SEAT = 'orchestrator:77777777-8888-9999-aaaa-bbbbbbbbbbbb';
const SEAT2 = 'orchestrator:12345678-9abc-def0-1234-56789abcdef0';
const QUEUE_DB = () => path.join(git(CANONICAL, 'rev-parse', '--path-format=absolute', '--git-common-dir').trim(), 'wa-landing-queue', 'queue.sqlite');
const seatRows = seat => {
  const db = new DatabaseSync(QUEUE_DB());
  try { return db.prepare('SELECT * FROM seats WHERE seat=?').all(seat); } finally { db.close(); }
};
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const said = r => r.stdout + r.stderr;
const children = [];
const startSeat = async (seat, extra = []) => {
  const child = lander(['seat', '--owner', seat, '--hold', '600', ...extra]);
  children.push(child);
  await waitFor(child, /seat \S+ HELD by pid \d+/, `the seat ${seat} to be held`);
  return child;
};

async function seatCases() {
  // NO SEAT PROCESS, NO OWNER: the name alone is never enough.
  const none = q(['acquire', '--branch', 'change/seat-none', '--owner', SEAT, '--no-wait']);
  check('a seat no process holds is refused owner_seat_none, and the refusal says how to hold one',
    none.status === 75 && /owner_seat_none/.test(none.stderr) && /landing-queue\.mjs seat --owner/.test(none.stderr), said(none));
  const malformed = q(['acquire', '--branch', 'change/seat-bad', '--owner', 'orchestrator:not-a-uuid', '--no-wait']);
  check('a malformed seat is refused by name', malformed.status === 75 && /owner_orchestrator_seat_malformed/.test(malformed.stderr), said(malformed));
  const malformedSeat = q(['seat', '--owner', 'orchestrator:not-a-uuid']);
  check('...and the seat command refuses to hold it', malformedSeat.status === 75 && /owner_orchestrator_seat_malformed/.test(malformedSeat.stderr), said(malformedSeat));

  // A SEAT ALWAYS ENDS BY ITSELF: --hold is required and bounded, because the process proves only that IT lives.
  const noHold = q(['seat', '--owner', SEAT]);
  check('a seat without --hold is refused as usage, and the refusal says to renew',
    noHold.status === 75 && /usage: seat needs --hold/.test(noHold.stderr) && /renew/.test(noHold.stderr) && seatRows(SEAT).length === 0, said(noHold));
  const tooLong = q(['seat', '--owner', SEAT, '--hold', '7201']);
  check('a hold past 7200s is refused seat_hold_too_long, and nothing is written',
    tooLong.status === 75 && /seat_hold_too_long/.test(tooLong.stderr) && /renew/.test(tooLong.stderr) && seatRows(SEAT).length === 0, said(tooLong));

  // A LIVE SEAT IS ACCEPTED, with its pid, boot and heartbeat as the evidence.
  const seat = await startSeat(SEAT, ['--heartbeat', '1']);
  check('the seat line names when it ends, in UTC', /for 600s, until \d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z \(renew/.test(seat.out), seat.out);
  const rows = seatRows(SEAT);
  check('the seat process wrote one row with its own pid and boot',
    rows.length === 1 && rows[0].pid === seat.pid && rows[0].boot.length > 0, JSON.stringify(rows));
  // LAND ACCEPTS IT: a real landing of a small branch, owned by the seat.
  branch('change/seat-land', 'docs/seat.md', '# landed by a seat\n');
  const landed = q(['land', '--branch', 'change/seat-land', '--owner', SEAT, '--checks', 'echo fixture-checks-ran']);
  check('land accepts the live seat and lands the branch', landed.status === 0 && /seat-process/.test(said(landed))
    && git(CANONICAL, 'log', '-1', '--format=%s', 'origin/main').includes('change/seat-land'), said(landed));

  // PROVE ACCEPTS IT: the same owner check, a stub ship check.
  const STUB = '#!/usr/bin/env bash\nif [ "${1:-}" = --plan ]; then echo "plan narrow 1 row(s)"; exit 0; fi\necho "stub ship-check green"; exit 0\n';
  branch('change/seat-prove', 'scripts/ship-check.sh', STUB);
  const tree = path.join(WORK, 'worker-tree-seat');
  git(CANONICAL, 'worktree', 'add', '-q', tree, 'change/seat-prove');
  const proved = q(['prove', '--branch', 'change/seat-prove', '--worktree', tree, '--owner', SEAT]);
  check('prove accepts the live seat (the owner check passes and the proof runs)',
    proved.status === 0 && /green in \d+s/.test(said(proved)) && !/owner_/.test(said(proved)), said(proved));

  const accepted = q(['acquire', '--branch', 'change/seat-live', '--owner', SEAT, '--no-wait']);
  check('acquire accepts a live seat as seat-process', /enqueued for orchestrator:\S+ \(seat-process\)/.test(accepted.stdout), said(accepted));
  const enqueued = qJson(['history', '--limit', '50']).filter(e => e.action === 'enqueued' && /change\/seat-live/.test(e.detail));
  check('the queue records the seat as the owner, with its provenance', enqueued.length === 1 && enqueued[0].detail.includes(SEAT + ' (seat-process)'), JSON.stringify(enqueued));
  const db = new DatabaseSync(QUEUE_DB());
  const evidence = JSON.parse(db.prepare("SELECT owner_evidence FROM queue WHERE branch='change/seat-live'").get().owner_evidence);
  db.close();
  check('its evidence is the seat pid, boot and heartbeat age',
    evidence.pid === seat.pid && typeof evidence.boot === 'string' && evidence.boot.length > 0 && evidence.heartbeat_seconds_ago <= 2, JSON.stringify(evidence));
  await sleep(2500);
  const beaten = seatRows(SEAT)[0];
  check('the seat refreshes its heartbeat', beaten && beaten.heartbeat_at > rows[0].heartbeat_at, JSON.stringify([rows[0], beaten]));

  // ONE SEAT, ONE PROCESS: a second seat for the same uuid is refused while the first is live.
  const second = q(['seat', '--owner', SEAT, '--hold', '5']);
  check('a second seat for a uuid a live seat holds is refused seat_held, naming the holder',
    second.status === 75 && /seat_held/.test(second.stderr) && second.stderr.includes(`pid ${seat.pid}`), said(second));
  check('...and the first seat\'s row is untouched', seatRows(SEAT)[0].pid === seat.pid, JSON.stringify(seatRows(SEAT)));

  // A STALE HEARTBEAT IS REFUSED: the seat process is stopped (alive, not beating) and its heartbeat is old.
  process.kill(seat.pid, 'SIGSTOP');
  const sdb = new DatabaseSync(QUEUE_DB());
  sdb.prepare('UPDATE seats SET heartbeat_at=heartbeat_at-600 WHERE seat=?').run(SEAT);
  sdb.close();
  const stale = q(['acquire', '--branch', 'change/seat-stale', '--owner', SEAT, '--no-wait']);
  check('a seat whose heartbeat is stale is refused owner_seat_stale, naming its pid and age',
    stale.status === 75 && /owner_seat_stale/.test(stale.stderr) && stale.stderr.includes(`pid ${seat.pid}`) && /heartbeat is \d+s old/.test(stale.stderr), said(stale));

  // THE SEAT PROCESS KILLED: its row stays (SIGKILL runs no handler), and is read as ended, by name.
  process.kill(seat.pid, 'SIGKILL');
  process.kill(seat.pid, 'SIGCONT');
  await seat.ended;
  check('(a SIGKILLed seat leaves its row behind)', seatRows(SEAT).length === 1, JSON.stringify(seatRows(SEAT)));
  const dead = q(['acquire', '--branch', 'change/seat-dead', '--owner', SEAT, '--no-wait']);
  check('a killed seat is refused owner_seat_ended, naming the dead pid',
    dead.status === 75 && /owner_seat_ended/.test(dead.stderr) && dead.stderr.includes(`pid ${seat.pid} is not alive`), said(dead));
  const landDead = q(['land', '--branch', 'change/seat-dead', '--owner', SEAT, '--checks', 'echo fixture-checks-ran']);
  check('...and land refuses it the same way', landDead.status === 75 && /owner_seat_ended/.test(landDead.stderr), said(landDead));

  // A NEW SEAT TAKES OVER A DEAD ROW, and says so; a signal ends it and removes its row.
  const again = await startSeat(SEAT);
  check('a new seat takes over the dead row and says what it was', /took over a row that was owner_seat_ended/.test(again.out), again.out);
  const other = await startSeat(SEAT2);
  check('another uuid is its own seat', /\(seat-process\)/.test(q(['acquire', '--branch', 'change/seat-two', '--owner', SEAT2, '--no-wait']).stdout));
  again.kill('SIGTERM');
  await again.ended;
  check('a seat ended by SIGTERM exits 0 and removes its own row',
    again.code === 0 && /ended: signal SIGTERM/.test(again.out) && seatRows(SEAT).length === 0, again.out + JSON.stringify(seatRows(SEAT)));
  const gone = q(['acquire', '--branch', 'change/seat-gone', '--owner', SEAT, '--no-wait']);
  check('after it ends the seat is refused owner_seat_none', gone.status === 75 && /owner_seat_none/.test(gone.stderr), said(gone));
  check('...while the other seat is still accepted', /\(seat-process\)/.test(q(['acquire', '--branch', 'change/seat-two', '--owner', SEAT2, '--no-wait']).stdout));
  other.kill('SIGINT');
  await other.ended;

  // A SEAT PAST ITS HOLD IS ENDED even while its process is still there (it would end on its own timer; here the row
  // says the hold is over before the timer fires).
  const overdue = await startSeat(SEAT);
  const odb = new DatabaseSync(QUEUE_DB());
  odb.prepare('UPDATE seats SET hold_until=? WHERE seat=?').run(Math.floor(Date.now() / 1000) - 1, SEAT);
  odb.close();
  const past = q(['acquire', '--branch', 'change/seat-past-hold', '--owner', SEAT, '--no-wait']);
  check('a seat past its hold_until with the process alive is refused owner_seat_ended, naming the hold',
    overdue.exitCode === null && past.status === 75 && /owner_seat_ended/.test(past.stderr) && /its hold ended at .*Z/.test(past.stderr)
      && past.stderr.includes(`pid ${overdue.pid} is still there`), said(past));
  overdue.kill('SIGTERM');
  await overdue.ended;

  // --hold ENDS THE SEAT BY ITSELF.
  const held = lander(['seat', '--owner', SEAT, '--hold', '1']);
  children.push(held);
  await held.ended;
  check('--hold ends the seat after its seconds and removes the row',
    held.code === 0 && /its hold of 1s is over/.test(held.out) && seatRows(SEAT).length === 0, held.out);

  // THE SESSION PATHS ARE UNCHANGED.
  const known = q(['acquire', '--branch', 'change/known-owner', '--owner', SESSION, '--no-wait']);
  check('a live session id from the ledger is still ledger-live-session', /\(ledger-live-session\)/.test(known.stdout), said(known));
  const unknown = q(['acquire', '--branch', 'change/x', '--owner', OTHER, '--no-wait']);
  check('an unknown uuid is still owner_unknown_to_harness', unknown.status === 75 && /owner_unknown_to_harness/.test(unknown.stderr), said(unknown));
  const fromEnv = q(['acquire', '--branch', 'change/env-owner', '--no-wait'], {env: {WASM_AGENT_SESSION_ID: SESSION}});
  check('the harness marker is still harness-env', /\(harness-env\)/.test(fromEnv.stdout), said(fromEnv));
  const name = q(['acquire', '--branch', 'change/x', '--owner', 'wt-queue', '--no-wait']);
  check('a directory name is still owner_not_a_session_id', name.status === 75 && /owner_not_a_session_id/.test(name.stderr), said(name));
}

await fx.run(async () => {
  fixture();
  try { await seatCases(); }
  finally {
    // A red case must not leave a seat process behind: the row would never end.
    for (const child of children) if (child.exitCode === null && child.signalCode === null) { try { process.kill(child.pid, 'SIGCONT'); child.kill('SIGKILL'); } catch {} }
  }
});
