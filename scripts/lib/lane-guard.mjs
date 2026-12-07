// THE SESSION GUARD, one copy (moved verbatim from scripts/landing-queue.mjs, 04/12, change/wa-owns-the-lane):
// landing-queue.mjs refuses land/reconcile with it, and scripts/lane-owner.mjs refuses an operator verb (grant, clear,
// install-unit) with it - one rule for "is this a session asking", so the two can never disagree.
import fs from 'node:fs';
import path from 'node:path';

export const LANE_MARKERS = ['WASM_AGENT_SESSION_ID', 'WA_SESSION_ID', 'WA_SESSION', 'WA_MISSION'];

/// The worker/session fact, named, or null. `opts.env`/`opts.ppidWalk` are the row's seam: a test cannot manufacture a
/// `wa chat` ancestor, and refusing to test the rule because of that is how a guard rots.
export function sessionContext(opts = {}) {
  const env = opts.env || process.env;
  for (const marker of LANE_MARKERS) {
    const value = env[marker];
    if (typeof value === 'string' && value.trim() !== '') return `${marker} is set`;
  }
  // BY ROLE (Victor, 07/12): a turn alone is not a worker - a top-level session runs in turns too. The host stamps a
  // subagent task WASM_AGENT_PROVENANCE=child, and that is the fact that makes it one.
  if (String(env.WASM_AGENT_PROVENANCE || '') === 'child') return 'WASM_AGENT_PROVENANCE=child';
  const ancestor = (opts.ppidWalk || waAncestor)();
  return ancestor ? `this process runs under ${ancestor}` : null;
}

/// Is an ancestor of this process a `wa` CLI? The rule is scripts/lib/turn-guard.sh's: the first token that is not an
/// option is the subcommand, and `serve` is the node - everything else is a session (chat, run, call, ...).
export function waAncestor(startPid = process.pid) {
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
      const subcommand = argv.slice(1).find(arg => !arg.startsWith('-')) || '';
      return subcommand === 'serve' ? null : `wa ${subcommand}`.trim();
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
// WHAT IT READS. The host stamps the shells of spawned work (rust/wa-operations-runner: a subagent task carries
// WASM_AGENT_PROVENANCE=child and WASM_AGENT_IN_TURN=1, a node-run turn WASM_AGENT_IN_TURN=1), the factory stamps its
// workers (LANE_MARKERS), and /proc says what is above this process. Top-level is the NARROW case and everything
// unknown is spawned: exactly one wa session above, on a terminal, whose parent is a shell with no script to run.
//
// WHAT IT IS NOT. A wall. A process that detaches from its parent (setsid) has no wa above it and reads as the
// operator - true of sessionContext above since the day it was written. This stops an honest session from taking a
// verb that is not its own; the boundary that cannot be skipped is still the remote's.

const PROMPT_SHELLS = new Set(['bash', 'zsh', 'fish', 'sh', 'dash', 'ksh', 'nu', 'elvish', 'xonsh']);
const isWaSession = (p) => (p.base === 'wa' || p.base === 'wa.exe') && (p.argv.slice(1).find(arg => !arg.startsWith('-')) || '') !== 'serve';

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
  if (String(env.WASM_AGENT_PROVENANCE || '') === 'child') return spawned('WASM_AGENT_PROVENANCE=child: a subagent task');
  const above = (opts.lineage || lineage)();
  const sessions = above.filter(isWaSession);
  if (sessions.length === 0) return {allowed: true, who: 'operator', why: 'no wa session is above this process'};
  if (sessions.length > 1) return spawned(`wa (pid ${sessions[0].pid}) was started under another wa session (pid ${sessions[1].pid})`);
  const session = sessions[0];
  const parent = above[above.indexOf(session) + 1];
  if (!session.tty) return spawned(`wa (pid ${session.pid}) has no terminal`);
  if (!parent) return spawned(`what started wa (pid ${session.pid}) cannot be read`);
  if (!PROMPT_SHELLS.has(parent.base)) return spawned(`wa (pid ${session.pid}) was started by ${parent.base || 'an unnamed program'}, not by a shell`);
  if (parent.argv.slice(1).some(arg => !arg.startsWith('-') || arg === '-c')) return spawned(`wa (pid ${session.pid}) was started by a script (${parent.argv.slice(0, 3).join(' ')}), not typed at a prompt`);
  return {allowed: true, who: 'top-level session', why: `wa (pid ${session.pid}) was typed at a ${parent.base} prompt on a terminal`};
}
