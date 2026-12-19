// THE SESSION GUARD, one copy (moved verbatim from scripts/landing-queue.mjs, 04/12, change/wa-owns-the-lane):
// landing-queue.mjs refuses land/reconcile with it, and scripts/lane-owner.mjs refuses an operator verb (grant, clear,
// install-unit) with it - one rule for "is this a session asking", so the two can never disagree.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

/// The wa subcommands that are doors, not sessions (see waAncestor and isWaSession).
export const WA_DOORS = new Set(['factory']);

/// WHICH SUBCOMMAND IS THIS wa RUNNING? One reader for both rules below: the first argument that is not an option
/// and not an option's VALUE. `wa --db <file> factory land` read its ledger's path as the subcommand (07/12), so a
/// door on a scratch ledger was "a session", and `wa --db <file> serve` would not have been the node.
const WA_VALUED = new Set(['--db']);
export function waSubcommand(argv) {
  for (let i = 1; i < argv.length; i += 1) {
    if (WA_VALUED.has(argv[i])) { i += 1; continue; }
    if (!argv[i].startsWith('-')) return argv[i];
  }
  return '';
}

export const LANE_MARKERS = ['WASM_AGENT_SESSION_ID', 'WA_SESSION_ID', 'WA_SESSION', 'WA_MISSION'];

/// The worker/session fact, named, or null. `opts.env`/`opts.ppidWalk` are the row's seam: a test cannot manufacture a
/// `wa chat` ancestor, and refusing to test the rule because of that is how a guard rots.
export function sessionContext(opts = {}) {
  const env = opts.env || process.env;
  for (const marker of LANE_MARKERS) {
    const value = env[marker];
    if (typeof value === 'string' && value.trim() !== '') return `${marker} is set`;
  }
  if (String(env.WASM_AGENT_IN_TURN || '') === '1') return 'WASM_AGENT_IN_TURN=1';
  const ancestor = (opts.ppidWalk || waAncestor)();
  return ancestor ? `this process runs under ${ancestor}` : null;
}

/// Is an ancestor of this process a `wa` CLI? The rule is scripts/lib/turn-guard.sh's: the first token that is not an
/// option is the subcommand, and `serve` is the node - everything else is a session (chat, run, call, ...).
/// `opts.node` (factory-unjam 15/12): also answer `wa serve` - a prove judged inside the node's own process tree is
/// judged where the update rows refuse (landing-queue.mjs outsideWa), so that caller needs the node too.
export function waAncestor(startPid = process.pid, opts = {}) {
  let pid = startPid;
  for (let hops = 0; hops < 40 && pid > 1; hops++) {
    let status;
    try { status = fs.readFileSync(`/proc/${pid}/stat`, 'utf8'); } catch { return null; }
    const rest = status.slice(status.lastIndexOf(')') + 2).split(' ');
    const ppid = Number(rest[1]);
    if (!Number.isFinite(ppid) || ppid <= 1) return null;
    let cmdline = '';
    try { cmdline = fs.readFileSync(`/proc/${ppid}/cmdline`, 'utf8').split('\0').filter(Boolean).join(' '); } catch { return null; }
    const argv = cmdline.split(' ').filter(Boolean);
    const base = path.basename(argv[0] || '');
    if (base === 'wa' || base === 'wa.exe') {
      const subcommand = waSubcommand(argv);
      // A DOOR IS NOT A SESSION (07/12): `wa factory ...` runs no model and holds no turn - it is a command a session
      // (or a person) runs. It is looked THROUGH: what is above it decides, so a session's door is still a session's.
      if (WA_DOORS.has(subcommand)) { pid = ppid; continue; }
      if (subcommand === 'serve') return opts.node ? 'wa serve' : null;
      return `wa ${subcommand}`.trim();
    }
    pid = ppid;
  }
  return null;
}

// ---------------------------------------------------------------- who may use an operator's verb
//
// THE RULE (Victor, 04/12). A wa he started himself - typed at a prompt in his own terminal - is his own surface: it
// may use the operator's verbs (lane-owner clear/grant/revoke/reopen, queue approve) without asking him. A session
// SPAWNED for work may not: a subagent task, a factory worker, a wa started by another wa or by a script, a turn the
// node runs. Before this, lane-owner refused under ANY wa and queue.mjs approve asked nobody at all - so the session
// he was talking to could not clear a lane it had stopped, and a subagent could approve its own diff.
//
// AMENDED 08/12 by Victor: a TOP-LEVEL session may approve its own work - "top session should not need me for
// anything". The turn marker (WASM_AGENT_IN_TURN) is not the test it used to be: every tool call inside a session's
// turn carries it, top-level or not. What makes a caller spawned is its POSITION (a second wa, a worker, a script,
// no terminal: the lineage below) and WASM_AGENT_PROVENANCE=child (a subagent task). An approval by a top-level
// session is still recorded as a SELF-REVIEW, with the evidence in the audit line, and it still names one sha and
// one policy hash.
//
// WHAT IT READS. The host stamps the shells of spawned work (rust/wa-operations-runner: a subagent task carries
// WASM_AGENT_PROVENANCE=child and WASM_AGENT_IN_TURN=1, a node-run turn WASM_AGENT_IN_TURN=1), the factory stamps its
// workers (LANE_MARKERS), and /proc says what is above this process. Top-level is the NARROW case and everything
// unknown is spawned: exactly one wa session above, on a terminal, whose parent is a shell with no script to run.
//
// WHAT IT IS NOT. A wall. A process that detaches from its parent (setsid) has no wa above it and reads as the
// operator - true of sessionContext above since the day it was written. This stops an honest session from taking a
// verb that is not its own; the boundary that cannot be skipped is still the remote's.

const PROMPT_SHELLS = new Set(['bash', 'zsh', 'fish', 'sh', 'dash', 'ksh', 'nu', 'elvish', 'xonsh']);
const isWaSession = (p) => {
  if (p.base !== 'wa' && p.base !== 'wa.exe') return false;
  const subcommand = waSubcommand(p.argv);
  return subcommand !== 'serve' && !WA_DOORS.has(subcommand);
};

/// The processes above this one, nearest first: {pid, base, argv, tty}. `tty` is the controlling terminal's number,
/// 0 for none. Where /proc cannot be read the list ends there, and the caller treats what it cannot see as spawned.
export function lineage(startPid = process.pid) {
  const above = [];
  let pid = startPid;
  for (let hops = 0; hops < 40 && pid > 1; hops++) {
    let stat;
    try { stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8'); } catch { break; }
    const ppid = Number(stat.slice(stat.lastIndexOf(')') + 2).split(' ')[1]);
    if (!Number.isFinite(ppid) || ppid <= 1) break;
    let argv; let tty = 0;
    try { argv = fs.readFileSync(`/proc/${ppid}/cmdline`, 'utf8').split('\0').filter(Boolean); } catch { break; }
    try {
      const parent = fs.readFileSync(`/proc/${ppid}/stat`, 'utf8');
      tty = Number(parent.slice(parent.lastIndexOf(')') + 2).split(' ')[4]) || 0;
    } catch { tty = 0; }
    above.push({pid: ppid, base: path.basename(argv[0] || '').replace(/^-/, ''), argv, tty});
    pid = ppid;
  }
  return above;
}

/// {allowed, who: 'operator' | 'top-level session' | 'spawned session', why}. `opts.env`/`opts.lineage` are the row's
/// seam, as `ppidWalk` is sessionContext's.
export function operatorVerdict(opts = {}) {
  const env = opts.env || process.env;
  const spawned = (why) => ({allowed: false, who: 'spawned session', why});
  for (const marker of LANE_MARKERS) {
    const value = env[marker];
    if (typeof value === 'string' && value.trim() !== '') return spawned(`${marker} is set`);
  }
  // A TURN IS NOT A SPAWN (Victor, 08/12: "top level session should be able to aprove its own work ... top session
  // should not need me for anything", and a top-level session carries a frontier model). WASM_AGENT_IN_TURN=1 says a
  // turn is running, and EVERY tool call a session makes carries it - so on its own it cannot decide who is asking.
  // The lineage below decides, and it is the part that knows: a turn inside the session a human typed is that
  // session's own judgement, recorded as a self-review; a turn inside a worker, under a second wa, or with
  // WASM_AGENT_PROVENANCE=child (refused just above) is still spawned work and still refused.
  const inTurn = String(env.WASM_AGENT_IN_TURN || '') === '1';
  if (String(env.WASM_AGENT_PROVENANCE || '') === 'child') return spawned('WASM_AGENT_PROVENANCE=child: a subagent task');
  const above = (opts.lineage || lineage)();
  const sessions = above.filter(isWaSession);
  if (sessions.length === 0) return {allowed: true, who: 'operator', in_turn: inTurn, why: 'no wa session is above this process'};
  if (sessions.length > 1) return spawned(`wa (pid ${sessions[0].pid}) was started under another wa session (pid ${sessions[1].pid})`);
  const session = sessions[0];
  const parent = above[above.indexOf(session) + 1];
  if (!session.tty) return spawned(`wa (pid ${session.pid}) has no terminal`);
  if (!parent) return spawned(`what started wa (pid ${session.pid}) cannot be read`);
  if (!PROMPT_SHELLS.has(parent.base)) return spawned(`wa (pid ${session.pid}) was started by ${parent.base || 'an unnamed program'}, not by a shell`);
  if (parent.argv.slice(1).some(arg => !arg.startsWith('-') || arg === '-c')) return spawned(`wa (pid ${session.pid}) was started by a script (${parent.argv.slice(0, 3).join(' ')}), not typed at a prompt`);
  return {allowed: true, who: 'top-level session', in_turn: inTurn,
    why: `wa (pid ${session.pid}) was typed at a ${parent.base} prompt on a terminal${inTurn ? ', and this call runs in that session\'s own turn' : ''}`};
}

// ---------------------------------------------------------------- which session is asking
//
// THE QUESTION (07/12, law 17). Every door of the factory needs the id of the session that asks - the lane names its
// owner by it, the sentinel wakes it - and nothing told a shell what it was: no marker is set in a top-level
// session's shell (a marker is how a SPAWNED one is told apart), so the id was typed by hand on every command, read
// out of notes, and once asked of the operator. MEASURED the same day: a session asked for a lease grant it could
// have made itself, because the command it had to type needed an id it could not read.
//
// WHAT ANSWERS IT: the record the host already writes. A shell a session runs is an operation; the operations
// supervisor writes <home>/.wasm-agent/operations/op-<micros>-<supervisor pid>-<n>/state.json with "session" before
// it starts the shell. So: the process just under a wa-operations-supervisor above us is that shell; its operation
// is the one this supervisor accepted last before the shell started. One read, no environment, no second record.
//
// THE EXPORTED ID FIRST (factory-boring item 10, measured 14/12): `wa factory land` run from a managed operation
// answered "session unknown" - the lineage reader found no operation record within 5 s of the shell's start. Since
// then the operations supervisor exports the id of the session that asked for an operation into its process
// (WA_OPERATION_SESSION, rust/wa-operation OPERATION_SESSION_ENV) and removes it from a sessionless one, so the
// variable, when set, is that answer; the lineage below remains the answer for a process started before it existed.
//
// UNKNOWN IS NULL. Two candidates that name different sessions, a supervisor with no record, a /proc that cannot be
// read: {session: null, why}. A caller that needs the id says so and names --session.

function procStart(pid) {
  // Seconds since the epoch at which <pid> started: field 22 of stat (clock ticks since boot) over btime.
  try {
    const stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8');
    const ticks = Number(stat.slice(stat.lastIndexOf(')') + 2).split(' ')[19]);
    const btime = Number((fs.readFileSync('/proc/stat', 'utf8').match(/^btime (\d+)/m) || [])[1]);
    if (!Number.isFinite(ticks) || !Number.isFinite(btime)) return null;
    return btime + ticks / 100;
  } catch { return null; }
}
function operationsOf(home, supervisorPid) {
  const dir = path.join(home, '.wasm-agent', 'operations');
  let names; try { names = fs.readdirSync(dir); } catch { return []; }
  const mark = `-${supervisorPid}-`;
  const rows = [];
  for (const name of names) {
    if (!name.startsWith('op-') || !name.includes(mark)) continue;
    const micros = Number(name.split('-')[1]);
    if (Number.isFinite(micros)) rows.push({name, at: micros / 1e6, file: path.join(dir, name, 'state.json')});
  }
  return rows;
}
function sessionOfOperation(file) {
  try { const s = JSON.parse(fs.readFileSync(file, 'utf8')).session; return typeof s === 'string' && s !== '' ? s : null; } catch { return null; }
}

/// {session, operation, why}. `opts` are the row's seams: lineage, start(pid), operations(home, pid), sessionOf(file).
///
/// A DOOR HAS A SUPERVISOR OF ITS OWN (measured 07/12, the first real `wa factory land`): `wa factory ...` runs its
/// commands through its own operations supervisor, whose records name no session - so the NEAREST supervisor above
/// a door's script is the door's, and the proof it started had no owner. Every supervisor above is asked, nearest
/// first; one whose operation names no session is a door's and is looked through, as the guard looks through the
/// door itself. A tie between two sessions is still nobody's to break.
// THE LINEAGE IS THE AUTHORITY; THE EXPORTED ID ONLY FILLS ITS GAP (14/12 review of item 10). Any process may set an
// environment variable, so trusting WA_OPERATION_SESSION first would let a worker name its top-level parent's session
// and land as that parent - the very thing the lane refuses a worker. So: the lineage answers when it can, and an
// exported id that disagrees with it is refused; when the lineage cannot answer, the exported id is used only by a
// caller that is not spawned work (WASM_AGENT_PROVENANCE=child is never believed about its own session).
export function callerSession(opts = {}) {
  const env = opts.env || process.env;
  const exported = String(env.WA_OPERATION_SESSION || '').trim();
  const found = sessionFromLineage(opts);
  if (!exported) return found;
  if (found.session) {
    if (found.session === exported) return found;
    return {session: null, operation: null,
      why: `WA_OPERATION_SESSION names ${exported} but the process lineage says ${found.session}: refused`};
  }
  if (String(env.WASM_AGENT_PROVENANCE || '') === 'child') {
    return {session: null, operation: null,
      why: `a subagent task's WA_OPERATION_SESSION is not believed (${found.why})`};
  }
  return {session: exported, operation: null, why: null};
}

function sessionFromLineage(opts = {}) {
  const home = opts.home || os.homedir();
  const above = (opts.lineage || lineage)();
  const read = opts.sessionOf || sessionOfOperation;
  let why = 'no operations supervisor is above this process: it was not started by a session';
  for (let index = 0; index < above.length; index += 1) {
    if (above[index].base !== 'wa-operations-supervisor') continue;
    const supervisor = above[index];
    const shellPid = index === 0 ? (opts.self || process.pid) : above[index - 1].pid;
    const started = (opts.start || procStart)(shellPid);
    if (started === null) { why = `when pid ${shellPid} started cannot be read`; continue; }
    const near = (opts.operations || operationsOf)(home, supervisor.pid)
      .filter(row => row.at <= started + 0.5 && row.at >= started - 5)
      .sort((a, b) => b.at - a.at);
    if (near.length === 0) { why = `supervisor ${supervisor.pid} recorded no operation in the 5 s before pid ${shellPid} started`; continue; }
    const session = read(near[0].file);
    if (!session) { why = `operation ${near[0].name} names no session`; continue; }
    // A second operation as close as the first that names ANOTHER session is a tie nobody can break from here.
    const rival = near.slice(1).find(row => near[0].at - row.at < 0.05 && read(row.file) && read(row.file) !== session);
    if (rival) return {session: null, operation: null, why: `operations ${near[0].name} and ${rival.name} started together and name two sessions`};
    return {session, operation: near[0].name, why: null};
  }
  return {session: null, operation: null, why};
}
