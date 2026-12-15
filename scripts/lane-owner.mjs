#!/usr/bin/env node
// The land lane's owner, from the command line (Victor 04/12: "we should be able to subscribe to a lane and own it").
//
//   node scripts/lane-owner.mjs grant --session <id> [--hours 24]   OPERATOR: lease the land lane to one wa session
//   node scripts/lane-owner.mjs revoke                              anyone: end the lease (it only removes power)
//   node scripts/lane-owner.mjs status [--json]                     the lease, STOPPED, the unit, the queue
//   node scripts/lane-owner.mjs whoami [--json]                     the asking session, and what the lane lets it do
//   node scripts/lane-owner.mjs request --branch <b> [--session <id>] [--mission <m>]
//                                                                   the OWNER: queue a PROVEN branch for the lane
//   node scripts/lane-owner.mjs review --id <n> --sha <sha> --verdict APPROVE|APPROVE_WITH_FIXES|REJECT [--findings <text>] [--reviewer <session>]
//                                                                   an INDEPENDENT reviewer records its verdict on a request
//                                                                   waiting on review (never the owner or its child)
//   node scripts/lane-owner.mjs clear                               OPERATOR: lift STOPPED after a red landing
//   node scripts/lane-owner.mjs hold --why <reason>                 OPERATOR: pause admission (nothing new lands)
//   node scripts/lane-owner.mjs release-hold                        OPERATOR: lift the hold; queued requests go on
//   node scripts/lane-owner.mjs install-unit                        OPERATOR: the lane's own systemd user unit
//
// WHO LANDS (land-free, Victor 15/12): ANY top-level session, its own proven tip, in parallel with every other one -
// no lease, no operator verb. The lease is only a seat's (orchestrator:*) way in; HOLD is the operator's pause.
// WHAT A SESSION CAN DO HERE: ask. `request` checks who asks (authority), the exact tip and a green proof of it, then
// submits through scripts/queue.mjs - the same door, so policies/landing-policy.json still stops a reviewed path at
// needs_review. Nothing here merges, pushes or reads land.token; the runner (scripts/q-runner.mjs --lander
// landing-queue, in its unit) does that, and re-checks everything before it lands (lib/lane-lease.mjs admit).
// The operator verbs refuse inside a wa session by landing-queue's own rule (lib/lane-guard.mjs).
//
// Exit codes: 0 ok; 2 usage; 3 refused (said why, nothing written); 5 refused by policy.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {execFileSync, spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {operatorVerdict, callerSession} from './lib/lane-guard.mjs';
import {authority, grant, revoke, leaseActive, readLease, stopped, clearStop, held, hold, releaseHold, inFlight, audit, greenProof, reopenRejected, recordMachineReview, REVIEW_LINES, DEFAULT_HOURS} from './lib/lane-lease.mjs';
import {notifyOwner} from './lib/queue/wake.mjs';
import {openJournal, transition, lastState} from './lib/queue/journal.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO_OF_THIS_SCRIPT = path.resolve(HERE, '..');
const UNIT = 'wa-land-lane.service';

function parseArgs(argv) {
  const out = {_: [], flags: {}};
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (!a.startsWith('--')) { out._.push(a); continue; }
    const key = a.slice(2);
    if (key === 'json') { out.flags.json = true; continue; }
    out.flags[key] = argv[i + 1]; i += 1;
  }
  return out;
}
const say = (line) => process.stdout.write(`${line}\n`);
function refuse(code, line) { process.stderr.write(`lane-owner: ${line}\n`); process.exit(code); }

// THE OPERATOR'S VERBS ARE NOT A SPAWNED SESSION'S (Victor, 04/12; scripts/lib/lane-guard.mjs operatorVerdict). The
// operator may, and so may a wa he typed at his own prompt - that session is his surface, and making him leave it to
// clear a lane it had stopped bought nothing. A subagent, a worker, a wa under a wa or a node-run turn may not: a
// worker that could grant itself the lane would make the lease decorative. A verb a session takes is written to the
// lane's log with who took it.
function operatorOnly(verb) {
  const verdict = operatorVerdict();
  if (!verdict.allowed) refuse(3, `${verb} is the operator's: refused inside a wa session (${verdict.why}). Run it in your own terminal, or from a wa you started there yourself; nothing was written.`);
  if (verdict.who !== 'operator') audit(home, {event: 'operator_verb_by_session', verb, who: verdict.who, why: verdict.why});
}

function canonicalRepo() {
  // The lander's repo is the canonical checkout - the lane's shape. No environment override (an override is a bypass).
  return path.join(os.homedir(), 'wasm-agent', 'checkout');
}
function git(repo, ...args) { return execFileSync('git', ['-C', repo, ...args], {encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe']}).trim(); }

function proofs(repo) {
  const out = spawnSync(process.execPath, [path.join(repo, 'scripts', 'landing-queue.mjs'), 'history', '--proves', '--json', '--limit', '400'],
    {cwd: repo, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024});
  try { return JSON.parse(out.stdout || '[]'); } catch { return []; }
}

function unitText(node) {
  return [
    '[Unit]',
    'Description=wa land lane: lands PROVEN requests of the leased owner session (scripts/q-runner.mjs --lander landing-queue)',
    '',
    '[Service]',
    'WorkingDirectory=%h/wasm-agent/checkout',
    // MEASURED 05/12: this unit inherited the systemd manager's PATH. After a reboot that PATH had no
    // ~/.local/bin, so `wa` was not on it, the component pin gate could not read a closure and answered
    // `unknown`, and EVERY landing was refused `component_gate_unknown`. A unit that states its own PATH
    // cannot be broken by a reboot, and it records what the lander actually ran with.
    'Environment="PATH=%h/.local/bin:%h/.local/share/mise/shims:%h/.cargo/bin:/usr/local/bin:/usr/bin:/bin"',
    `ExecStart=${node} %h/wasm-agent/checkout/scripts/q-runner.mjs --lander landing-queue --repo %h/wasm-agent/q-clone`,
    'Restart=on-failure',
    'RestartSec=30',
    '',
    '[Install]',
    'WantedBy=default.target',
    '',
  ].join('\n');
}

const {_: [cmd], flags} = parseArgs(process.argv.slice(2));
const home = os.homedir();
const journalFile = () => path.join(home, '.wasm-agent', 'lane', 'landing-queue.db');

if (cmd === 'grant') {
  operatorOnly('grant');
  try {
    const lease = grant({home, session: flags.session, hours: flags.hours ?? DEFAULT_HOURS});
    say(`granted: the land lane is leased to session ${lease.session} until ${new Date(lease.expires_at * 1000).toISOString()}`);
  } catch (error) { refuse(2, error.message); }
} else if (cmd === 'revoke') {
  const was = revoke({home, why: flags.why || 'revoked'});
  say(was ? `revoked: session ${was.session} no longer owns the land lane` : 'no lease to revoke');
} else if (cmd === 'hold') {
  operatorOnly('hold');
  try { const body = hold(home, {why: flags.why}); say(`held: the lane admits nothing new until release-hold (${body.why})`); }
  catch (error) { refuse(2, error.message); }
} else if (cmd === 'release-hold') {
  operatorOnly('release-hold');
  const was = releaseHold(home);
  say(was ? `released: the lane was HELD since ${was.at} (${was.why}); queued requests go on` : 'the lane was not held');
} else if (cmd === 'clear') {
  operatorOnly('clear');
  const was = clearStop(home);
  say(was ? `cleared: the lane was STOPPED since ${was.at} (${was.why})` : 'the lane was not stopped');
} else if (cmd === 'status') {
  // `lease`, not `held`: held() is the HOLD reader imported above, and a local of that name shadowed it - measured
  // 15/12 on main 050dbd6f3: every `lane-owner.mjs status` died "TypeError: held is not a function".
  const lease = leaseActive({home});
  const stop = stopped(home);
  let unit = 'not installed';
  const active = spawnSync('systemctl', ['--user', 'is-active', UNIT], {encoding: 'utf8'});
  if (fs.existsSync(path.join(home, '.config', 'systemd', 'user', UNIT))) unit = (active.stdout || '').trim() || 'unknown';
  const paused = held(home);
  let flight = [];
  if (fs.existsSync(journalFile())) { const db = openJournal(journalFile()); try { flight = inFlight(db); } finally { db.close(); } }
  const out = {lease: lease.ok ? lease.lease : null, lease_problem: lease.ok ? null : lease.why, stopped: stop, held: paused, in_flight: flight, unit: {name: UNIT, state: unit}};
  if (flags.json) say(JSON.stringify(out));
  else {
    say('who lands: any top-level session, its own proven tip (no lease needed)');
    if (lease.ok) say(`seat lease: ${lease.lease.session} until ${new Date(lease.lease.expires_at * 1000).toISOString()} (granted by ${lease.lease.granted_by})`);
    say(stop ? `STOPPED since ${stop.at}: ${stop.why}` : 'running: not stopped');
    say(paused ? `HELD since ${paused.at} by ${paused.by}: ${paused.why}` : 'admitting: not held');
    if (!flight.length) say('in flight: nothing');
    for (const f of flight) say(`in flight: ${f.session}: ${f.requests.map((r) => `#${r.id} ${r.branch}@${r.sha} ${r.state}`).join(', ')}`);
    say(`unit: ${UNIT} ${unit}`);
  }
} else if (cmd === 'request') {
  // THE SESSION IS READ, NOT TYPED (lib/lane-guard.mjs callerSession): --session still names it, for a caller that
  // is not a session's shell; without the flag the asking session is the one whose operation this process is.
  const branch = flags.branch;
  const asking = flags.session ? {session: flags.session, why: null} : callerSession();
  const session = asking.session;
  if (!branch) refuse(2, 'usage: request --branch <change/x> [--session <id>] [--mission <m>]');
  if (!session) refuse(2, `refused: which session asks is unknown (${asking.why}); name it: request --session <id> --branch ${branch}. Nothing was queued.`);
  // A SUBAGENT NEVER ASKS (land-free): the host stamps its shells WASM_AGENT_PROVENANCE=child; the ledger's role is the
  // second answer (authority), for a caller that names a session it is not.
  if (String(process.env.WASM_AGENT_PROVENANCE || '') === 'child') refuse(3, 'refused: a subagent task does not land; its top-level session does. Nothing was queued.');
  // WHO MAY ASK is the lane's own answer (lib/lane-lease.mjs authority), the one the runner admits by.
  const who = authority({home, owner: session});
  if (!who.ok) refuse(3, `refused: ${who.why}. Nothing was queued.`);
  const repo = canonicalRepo();
  let sha;
  try { sha = git(repo, 'rev-parse', `refs/heads/${branch}^{commit}`); } catch { refuse(3, `refused: no branch ${branch} in ${repo}`); }
  const proof = greenProof(proofs(repo), sha);
  if (!proof) { audit(home, {event: 'request_refused', session, branch, sha, why: 'no_green_proof'}); refuse(3, `refused: no green proof of ${branch}@${sha.slice(0, 12)} - run landing-queue prove first. Nothing was queued.`); }
  let lines = 0;
  try {
    const stat = git(repo, 'diff', '--shortstat', `origin/main...${sha}`);
    lines = [...stat.matchAll(/(\d+) (?:insertion|deletion)/g)].reduce((n, m) => n + Number(m[1]), 0);
  } catch { lines = 0; }
  const mission = flags.mission || branch.replace(/^change\//, '');
  const sub = spawnSync(process.execPath, [path.join(REPO_OF_THIS_SCRIPT, 'scripts', 'queue.mjs'), 'submit', branch, sha, mission, '--note', `owner:${session}`, '--json', '--repo', repo],
    {encoding: 'utf8'});
  if (sub.status === 5) { audit(home, {event: 'request_refused', session, branch, sha, why: 'policy_never'}); refuse(5, (sub.stderr || '').trim()); }
  if (sub.status !== 0) refuse(3, `queue.mjs submit failed: ${(sub.stderr || sub.stdout || '').trim()}`);
  const queued = JSON.parse(sub.stdout.trim().split('\n').pop());
  // THE SAME BRANCH AND SHA, ASKED AGAIN AFTER THE LANE REFUSED ITS OWN OWNER CHECK (06/12): submit is idempotent,
  // so the request came back as the closed one and nothing ran - the owner had to mint a new sha and prove it
  // again to be heard. A rejection for a lane bug is reopened by the owner's own request; any other rejection is an
  // answer, and stays closed (reopenRejected decides which, the same rule the operator's reopen uses).
  if (queued.created === false) {
    const db = openJournal(path.join(home, '.wasm-agent', 'lane', 'landing-queue.db'));
    try {
      const closed = db.prepare('SELECT verdict FROM verdicts WHERE req = ?').get(queued.id);
      if (closed && closed.verdict === 'rejected') {
        const again = reopenRejected(db, queued.id, {why: `requested again by its owner ${session}`, home, by: 'its owner'});
        if (!again.ok) refuse(3, `refused: #${queued.id} ${branch}@${sha.slice(0, 12)} was rejected and stays closed - ${again.why}. Nothing was queued.`);
      }
      // THE LANE ALREADY PUT IT BACK (land-free): an environment rejection re-queues the same sha by itself; say so.
      const last = db.prepare('SELECT cause FROM transitions WHERE req = ? ORDER BY id DESC LIMIT 1').get(queued.id);
      if (last && String(last.cause || '').startsWith('re-queued:')) say(`#${queued.id} ${branch}@${sha.slice(0, 12)} ${last.cause}`);
    } finally { db.close(); }
  }
  let review = null;
  // THE SIZE GATE IS NOT THE ONLY ONE (06/12): a request that touches a reviewed path (the lane's own rules, the
  // installer, a key) waits for a person too, and the answer said only "queued" - the hold was found by reading the
  // queue database hours later. `queue.mjs submit` returns the reason; it is printed here with the command.
  { const db = openJournal(path.join(home, '.wasm-agent', 'lane', 'landing-queue.db'));
    try {
      if (lastState(db, queued.id) === 'needs_review') {
        const why = (() => { try { return db.prepare('SELECT evidence FROM transitions WHERE req = ? ORDER BY id DESC LIMIT 1').get(queued.id)?.evidence || ''; } catch { return ''; } })();
        review = String(why || 'a reviewed path').slice(0, 160);
      }
    } finally { db.close(); }
  }
  if (lines > REVIEW_LINES) {
    const db = openJournal(path.join(home, '.wasm-agent', 'lane', 'landing-queue.db'));
    if (lastState(db, queued.id) !== 'needs_review') transition(db, queued.id, 'needs_review', 'policy_refused', `${lines} changed lines > ${REVIEW_LINES}: an independent reviewer reads a diff this size`);
    db.close();
    review = `${lines} lines`;
  }
  audit(home, {event: 'requested', session, branch, sha, id: queued.id, proof_seconds: proof.seconds, lines, review});
  say(`queued #${queued.id}: ${branch}@${sha.slice(0, 12)} for owner ${session} (green proof ${proof.seconds}s, ${lines} lines)${review ? ` - WAITS FOR REVIEW: ${review}` : ''}`);
  if (review && /\(land-free 15\/12\)|only a person/.test(review)) say(`  the lane-policy guard: it lands when a PERSON approves it: node scripts/queue.mjs approve ${branch} ${sha}`);
  else if (review) say(`  it lands on an independent machine review (not this session or its child): node scripts/lane-owner.mjs review --id ${queued.id} --sha ${sha} --verdict APPROVE --findings '<what was read>'`);
} else if (cmd === 'review') {
  // WHO RECORDS IS READ, NOT TYPED (lib/lane-guard.mjs callerSession): the reviewer, or the session that started it.
  const asking = callerSession();
  if (!asking.session) refuse(3, `refused: which session records this review is unknown (${asking.why}); a review is recorded from the reviewer's or its starter's own shell. Nothing was written.`);
  const reviewer = flags.reviewer || asking.session;
  const db = openJournal(journalFile());
  let answer;
  try {
    answer = recordMachineReview(db, {home, id: flags.id, sha: flags.sha, reviewer, recorder: asking.session, verdict: String(flags.verdict || '').toUpperCase().replace(/ /g, '_'),
      findings: flags.findings || '', repo: canonicalRepo()});
  } finally { db.close(); }
  if (!answer.ok) refuse(3, `refused: ${answer.why}. Nothing was written.`);
  if (answer.owner) notifyOwner({owner: answer.owner, text: `lane: #${flags.id} ${answer.mark} - ${answer.state === 'queued' ? 'it lands next' : 'it is returned to you with the findings'}`});
  say(`recorded #${flags.id}: ${answer.mark} - ${answer.state === 'queued' ? 'queued: the lane lands it' : 'returned to its owner (rejected, class branch)'}`);
} else if (cmd === 'whoami') {
  // WHO IS ASKING, AS THE LANE SEES IT: the session (read from the operation this process is), whether it may use an
  // operator's verb, and whether the lane would take a request from it. Read-only; the factory's doors ask it once.
  const asking = flags.session ? {session: flags.session, operation: null, why: null} : callerSession();
  const verdict = operatorVerdict();
  const who = asking.session ? authority({home, owner: asking.session}) : {ok: false, why: asking.why};
  const out = {session: asking.session, operation: asking.operation || null, session_why: asking.why,
    who: verdict.who, operator_verbs: verdict.allowed, operator_why: verdict.why,
    may_ask_lane: who.ok === true, lane_basis: who.basis || null, lane_why: who.ok ? null : who.why};
  if (flags.json) say(JSON.stringify(out));
  else {
    say(`session: ${out.session || 'unknown - ' + out.session_why}`);
    say(`caller: ${out.who} (${out.operator_why})`);
    say(out.may_ask_lane ? `lane: it takes this session's requests (by ${out.lane_basis})` : `lane: it would refuse this session - ${out.lane_why}`);
  }
} else if (cmd === 'reopen') {
  operatorOnly('reopen');
  const id = flags.id;
  const db = openJournal(path.join(home, '.wasm-agent', 'lane', 'landing-queue.db'));
  let answer;
  try { answer = reopenRejected(db, id, {why: flags.why, home}); } finally { db.close(); }
  if (!answer.ok) refuse(3, `refused: ${answer.why}. Nothing was changed.`);
  say(`reopened #${answer.id}: it is queued again (rejected for lane bug ${answer.lane_bug}); the lane will take it when it is not stopped`);
} else if (cmd === 'install-unit') {
  operatorOnly('install-unit');
  const clone = path.join(home, 'wasm-agent', 'q-clone');
  if (!fs.existsSync(clone)) {
    const origin = git(canonicalRepo(), 'remote', 'get-url', 'origin');
    execFileSync('git', ['clone', '--quiet', origin, clone], {stdio: 'inherit'});
    say(`cloned the runner's own repository at ${clone}`);
  }
  const file = path.join(home, '.config', 'systemd', 'user', UNIT);
  fs.mkdirSync(path.dirname(file), {recursive: true});
  fs.writeFileSync(file, unitText(process.execPath));
  execFileSync('systemctl', ['--user', 'daemon-reload']);
  execFileSync('systemctl', ['--user', 'enable', '--now', UNIT]);
  audit(home, {event: 'unit_installed', unit: UNIT});
  say(`installed and started ${UNIT} (${file})`);
} else {
  refuse(2, 'usage: lane-owner.mjs grant|revoke|status|whoami|request|clear|install-unit (see the header)');
}
