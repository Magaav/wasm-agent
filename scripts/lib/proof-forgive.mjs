// A FLAKY ROW DOES NOT TURN A PROOF RED BY ITSELF (land-free item 5, Victor 15/12).
//
// MEASURED: E's proof ended `SHIP-FAIL nodes-probe-not-attached (red twice here, green twice on main)`, while `wa factory
// status` already listed nodes-probe-not-attached (and deploy-alive-hold, health-waiting-on-op, term-pair-mismatch, ...)
// as `not charged (24h): flaky`. The proof and the screen read two different judgements of the same row.
//
// THE RULE, ONE OWNER: the flaky list is the one the screen reads - <git dir>/wa-factory/items.tsv, kind `flaky`, in the
// last 24 h (lua/core/factory.lua M.items, WINDOW_S) - written by factory health and by ship-check's confirmation. A
// red row of a proof that is on that list is re-run ALONE (scripts/lib/health-row.sh health_row_at, the one owner of
// "is this row green at this commit") and charged to the branch only if it is red alone AND the branch touches its
// module (factory/module-map.json: a module whose `checks` names the row owns a path the branch changed). Every
// forgiven row is named with its reason in the proof log; a row that did not run alone is never forgiven.
import fs from 'node:fs';
import path from 'node:path';
import {spawnSync} from 'node:child_process';

export const FLAKY_WINDOW_S = 24 * 3600;

/// The names on the flaky list within the window: Map name -> the newest line's reason.
export function flakyList(text, now, windowS = FLAKY_WINDOW_S) {
  const out = new Map();
  for (const line of String(text || '').split('\n')) {
    const f = line.split('\t');
    if (f.length < 3 || f[1] !== 'flaky') continue;
    const at = Number(f[0]);
    if (!Number.isFinite(at) || now - at > windowS) continue;
    out.set(f[2], String(f[3] || 'flaky'));
  }
  return out;
}

function owns(pattern, file) {
  if (pattern.endsWith('/**')) return file.startsWith(pattern.slice(0, -2));
  return pattern === file;
}

/// The modules whose `checks` name this row, and whether the branch changed a path any of them owns.
export function touchesRowModule(map, row, changed) {
  const modules = ((map && map.modules) || []).filter((m) => (m.checks || []).includes(row));
  const hit = modules.filter((m) => changed.some((file) => (m.paths || []).some((p) => owns(p, file))));
  return {modules: modules.map((m) => m.id), touched: hit.map((m) => m.id)};
}

/// {forgiven: [{name, why}], charged: [{name, why}]}. `runAlone(name, section)` answers health_row_at's codes:
/// 0 green, 1 red, 2 the runner did not finish, 3 the row does not exist, 4 the row did not run.
export function forgive({names, flaky, changed, map, runAlone}) {
  const forgiven = [];
  const charged = [];
  for (const {name, section} of names) {
    if (!flaky.has(name)) { charged.push({name, why: 'not on the flaky list (24h)'}); continue; }
    const rc = runAlone(name, section);
    const reach = touchesRowModule(map, name, changed);
    if (rc === 0) { forgiven.push({name, why: `on the flaky list (24h: ${flaky.get(name).slice(0, 120)}) and green alone on this tree`}); continue; }
    if (rc !== 1) { charged.push({name, why: `on the flaky list, but it did not run alone (health_row_at ${rc}): not judged`}); continue; }
    if (reach.touched.length) { charged.push({name, why: `red alone, and the branch touches its module ${reach.touched.join(', ')}`}); continue; }
    forgiven.push({name, why: `on the flaky list (24h), red alone, and the branch touches none of its modules (${reach.modules.join(', ') || 'no module lists it'})`});
  }
  return {forgiven, charged};
}

/// The production runAlone: the row alone, in a scratch worktree of `repo` at `commit`, through health_row_at.
export function runAloneWith({repo, tree, commit, work, log, scriptsRoot}) {
  return (name, section) => {
    fs.mkdirSync(work, {recursive: true});
    const out = spawnSync('bash', ['-c', 'source "$1"; health_row_at "$2" "$3" "$4" "$5" "$6" "$7" "$8"', '_',
      path.join(scriptsRoot, 'scripts', 'lib', 'health-row.sh'), repo, tree, work, log, commit, section || 'check', name],
      {encoding: 'utf8', timeout: 1800_000, env: process.env});
    spawnSync('git', ['-C', repo, 'worktree', 'remove', '--force', tree], {encoding: 'utf8'});
    return out.status === null ? 2 : out.status;
  };
}
