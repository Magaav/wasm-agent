#!/usr/bin/env node
// HOW A VERDICT REACHES A SESSION THAT IS NOT LOOKING. One function, one carrier.
//
// DECISION 4 (Fable 27/11): keep `_orch/resume-when-idle.sh` for now, because its parked-session guard is
// the reason it works - the release gate parks workers, and a message delivered to a parked session is
// dropped. But write it as the ONE function the runner calls, so the carrier can be swapped for `tools.wake`
// later without touching the state machine.
//
// The wake is scheduled through systemd-run (v0's own mechanism): the unit is transient, it survives this
// process, and its output goes to the journal. `spawn` is injected so a row can assert the command without
// starting a unit.
import path from 'node:path';
import {spawn as spawnImpl, spawnSync as spawnSyncImpl} from 'node:child_process';

export function wakeUnitName(id) {
  return `orch-rework-q${id}`;
}

/// The exact command. Kept separate from running it so a reader (and a row) can see it whole.
export function wakeCommand({missionsDir, mission, file, id}) {
  const resume = path.join(missionsDir, '_orch', 'resume-when-idle.sh');
  const unit = wakeUnitName(id);
  return {
    unit,
    command: 'systemd-run',
    args: ['--user', `--unit=${unit}`, '--collect', `-p`, `WorkingDirectory=${missionsDir}`,
      'bash', '-c', `timeout 10800 bash ${resume} ${mission} ${file}`],
  };
}

/// THE OWNER HEARS THE VERDICT (land-free, Victor 15/12): the lane owns an admitted request to the end, so the session
/// that asked is TOLD, not polled - `wa steer <owner> <line>`, best-effort, and what happened is the return value (the
/// runner writes it to the lane's audit log). A session that has ended has nothing to steer; its verdict is still in
/// the journal and `wa factory land <branch>` reads it back.
export function notifyOwner({owner, text, spawnSync = null, bin = 'wa'}) {
  if (!owner || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(owner)) return {sent: false, why: 'the owner is not a session id (a seat is told nothing)'};
  const run = spawnSync || spawnSyncImpl;
  try {
    const out = run(bin, ['steer', owner, text], {encoding: 'utf8', timeout: 15_000, stdio: ['ignore', 'pipe', 'pipe']});
    if (out.error) return {sent: false, why: out.error.message};
    return {sent: out.status === 0, why: out.status === 0 ? null : String(out.stderr || out.stdout || `exit ${out.status}`).trim().slice(0, 200)};
  } catch (error) { return {sent: false, why: error.message}; }
}

/// Deliver: this is the ONE call the runner makes after writing a verdict that a worker has to act on.
export function wakeSession({missionsDir, mission, file, id, spawn = spawnImpl, dryRun = false}) {
  const spec = wakeCommand({missionsDir, mission, file, id});
  if (dryRun) return {...spec, started: false, why: 'dry run' };
  try {
    const child = spawn(spec.command, spec.args, {detached: true, stdio: 'ignore'});
    child.unref();
    return {...spec, started: true};
  } catch (error) {
    return {...spec, started: false, why: error.message };
  }
}
