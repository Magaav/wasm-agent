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
  if (String(env.WASM_AGENT_IN_TURN || '') === '1') return 'WASM_AGENT_IN_TURN=1';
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
