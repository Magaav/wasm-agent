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
import {DatabaseSync} from 'node:sqlite';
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

// A legacy steer has no owner check of its own. Only use it after a positive old-CLI
// probe, on the same ledger, and never into a held session. An unreadable ledger refuses.
function legacyTarget(ledger, owner) {
  const db = new DatabaseSync(ledger, {readOnly: true});
  try {
    return db.prepare(`SELECT 1 FROM sessions WHERE id=? AND user_id='master' AND node_id=''
      AND parent_session_id IS NULL AND COALESCE(objective,'') NOT IN ('subagent','remote')
      AND NOT EXISTS (SELECT 1 FROM self_wake_pauses WHERE session_id=sessions.id)`).get(owner);
  } finally { db.close(); }
}

// Only a structured request identity selects durable delivery; never parse the message.
// Unkeyed callers (review notices) retain the old contract. Old wa treats unknown
// flags as note TEXT, so probe without writing, and never fall back after a write.
export function notifyOwner({owner, text, key, ledger, spawnSync = null, bin = 'wa'}) {
  if (typeof owner !== 'string' || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(owner)) return {sent: false, why: 'the owner is not a session id (a seat is told nothing)'};
  const run = args => (spawnSync || spawnSyncImpl)(bin, ledger ? [...args, '--db', ledger] : args,
    {encoding: 'utf8', timeout: 15_000, stdio: ['ignore', 'pipe', 'pipe']});
  let via = 'steer';
  try {
    if (key !== undefined) {
      via = 'probe';
      if (!ledger || !/^[\w.:-]{1,128}$/.test(key) || typeof key !== 'string') return {sent: false, via, why: 'invalid delivery scope'};
      // No arguments prints this verb's usage (global --help is static).
      const probe = run(['session', 'note']);
      const help = String(probe.stdout || '');
      if (probe.error || probe.status !== 2 || !help.includes('wa session note <id>')) return {sent: false, via, why: 'note capability unknown'};
      if (help.includes('--wake --key <key>')) {
        via = 'inbox';
        const out = run(['session', 'note', '--wake', '--key', key, '--json', '--by', 'wa-land-lane', '--label', 'Landing', owner, '--', text]);
        let receipt;
        try { receipt = JSON.parse(out.stdout); } catch { /* An unknown effect is NOT a reason to steer. */ }
        if (out.error || out.status !== 0 || receipt?.ok !== true || receipt.session_id !== owner || receipt.source !== `cli-note:${key}`
            || receipt.quiet !== false || !Number.isSafeInteger(receipt.id) || receipt.id <= 0 || typeof receipt.deduplicated !== 'boolean') {
          return {sent: false, via, why: receipt?.error || 'no matching inbox receipt'};
        }
        return {sent: true, via, source: receipt.source, item: receipt.id, deduplicated: receipt.deduplicated};
      }
      if (!help.includes('[--label <word>] | wa session handover') || !legacyTarget(ledger, owner)) return {sent: false, via, why: 'legacy delivery not authorized'};
      via = 'legacy-steer';
    }
    const out = run(['steer', owner, text]);
    if (out.error) return {sent: false, via, why: out.error.message};
    return {sent: out.status === 0, via, why: out.status === 0 ? null : String(out.stderr || out.stdout || `exit ${out.status}`).trim().slice(0, 200)};
  } catch (error) { return {sent: false, via, why: error.message}; }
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
