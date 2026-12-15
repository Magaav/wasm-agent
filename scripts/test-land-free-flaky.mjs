#!/usr/bin/env node
// LAND-FREE, ITEM 5 (Victor 15/12): a flaky-listed row red in a proof is forgiven BY NAME when the branch does not
// touch its module.
//
// MEASURED: E's proof `SHIP-FAIL nodes-probe-not-attached (red twice here, green twice on main)`, while `wa factory
// status` listed nodes-probe-not-attached as `not charged (24h): flaky`. This row runs the real `landing-queue.mjs
// prove` on the queue fixture (scripts/lib/landing-queue-fixture.mjs) with a stub ship-check that fails one named row,
// the factory's flaky list (<git dir>/wa-factory/items.tsv, the file the screen reads) and the alone-run seam of
// scripts/lib/health-row.sh (WA_HEALTH_ROW):
//   A. on the list, green alone                         -> forgiven by name, the proof is GREEN;
//   B. on the list, red alone, its module untouched     -> forgiven by name, GREEN;
//   C. on the list, red alone, the branch touches it    -> charged, RED;
//   D. red, NOT on the list                             -> charged, RED (nothing is re-run);
// and the unit (scripts/lib/proof-forgive.mjs): a row that did not run alone is never forgiven.
import fs from 'node:fs';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {createQueueFixture, detachUnderWaCli} from './lib/landing-queue-fixture.mjs';

await detachUnderWaCli(import.meta.url);
const fx = createQueueFixture({part: 'land-free-flaky'});
const {CLI, WORK, CANONICAL, ENV, SESSION, check, git, fixture} = fx;

await fx.run(async () => {
fixture();
// Imported inside the run, so a tree without it fails by name and reports its verdict (detachUnderWaCli waits for it).
const {flakyList, forgive, touchesRowModule} = await import('./lib/proof-forgive.mjs');

// ---- the unit -----------------------------------------------------------------------------------------------------
const now = 1_800_000_000;
const list = flakyList(`${now - 60}\tflaky\tnodes-probe-not-attached\thealth: red in the full run, alone 1/1\t\n${now - 90000}\tflaky\told-row\tx\t\n${now}\tmain-red\tother\tx\t\n`, now);
check('the flaky list is the screen\'s: kind flaky, the last 24 h', list.has('nodes-probe-not-attached') && !list.has('old-row') && !list.has('other'), JSON.stringify([...list]));
const map = {modules: [{id: 'nodes', paths: ['lua/core/nodes.lua'], checks: ['nodes-probe-not-attached']}, {id: 'docs', paths: ['docs/**'], checks: []}]};
check('a row\'s module is the one whose checks name it', JSON.stringify(touchesRowModule(map, 'nodes-probe-not-attached', ['lua/core/nodes.lua'])) === JSON.stringify({modules: ['nodes'], touched: ['nodes']}), '');
for (const rc of [2, 3, 4]) {
  const j = forgive({names: [{name: 'nodes-probe-not-attached', section: 'check'}], flaky: list, changed: ['docs/a.md'], map, runAlone: () => rc});
  check(`a row that did not run alone (health_row_at ${rc}) is never forgiven`, j.charged.length === 1 && /not judged/.test(j.charged[0].why), JSON.stringify(j));
}

// ---- the real prove -------------------------------------------------------------------------------------------------
const ROW = 'nodes-probe-not-attached';
const STUB = '#!/usr/bin/env bash\nif [ "${1:-}" = --plan ]; then echo "plan narrow 1 row(s)"; exit 0; fi\n'
  + 'printf "check\\t%s\\n" "${STUB_ROW:-' + ROW + '}" >> "${WA_SHIP_FAILED:-/dev/null}"\n'
  + 'echo "SHIP-FAIL ${STUB_ROW:-' + ROW + '} (red twice here, green twice on main)"; exit 1\n';
const ALONE = path.join(WORK, 'alone.sh');
fs.writeFileSync(ALONE, '#!/usr/bin/env bash\necho "$3" >> "' + path.join(WORK, 'alone-runs') + '"\nexit "${STUB_ALONE_RC:-0}"\n', {mode: 0o755});
const MAP = JSON.stringify({version: 1, modules: map.modules}, null, 2) + '\n';
const itemsDir = path.join(git(CANONICAL, 'rev-parse', '--path-format=absolute', '--git-common-dir').trim(), 'wa-factory');
fs.mkdirSync(itemsDir, {recursive: true});
const t = Math.floor(Date.now() / 1000);
fs.appendFileSync(path.join(itemsDir, 'items.tsv'), `${t - 120}\tflaky\t${ROW}\thealth: red in the full run, alone 1/1 at 0123456789ab\t\n`);

const make = (name, file) => {
  git(CANONICAL, 'checkout', '-q', '-b', name, 'main');
  fs.mkdirSync(path.join(CANONICAL, 'factory'), {recursive: true});
  fs.writeFileSync(path.join(CANONICAL, 'factory', 'module-map.json'), MAP);
  fs.writeFileSync(path.join(CANONICAL, 'scripts', 'ship-check.sh'), STUB);
  fs.mkdirSync(path.dirname(path.join(CANONICAL, file)), {recursive: true});
  fs.writeFileSync(path.join(CANONICAL, file), `-- ${name}\n`);
  git(CANONICAL, 'add', '-A'); git(CANONICAL, 'commit', '-q', '-m', `${name}: ${file}`);
  git(CANONICAL, 'checkout', '-q', 'main');
  const tree = path.join(WORK, 'tree-' + name.replace(/\W/g, '-'));
  git(CANONICAL, 'worktree', 'add', '-q', tree, name);
  return tree;
};
const prove = (name, tree, env) => {
  const out = spawnSync(process.execPath, [CLI, 'prove', '--branch', name, '--worktree', tree, '--owner', SESSION, '--repo', CANONICAL],
    {encoding: 'utf8', env: {...ENV, WA_HEALTH_ROW: ALONE, ...env}, timeout: 300000});
  return {status: out.status, text: out.stdout + out.stderr};
};
const runs = () => (fs.existsSync(path.join(WORK, 'alone-runs')) ? fs.readFileSync(path.join(WORK, 'alone-runs'), 'utf8').trim().split('\n').filter(Boolean) : []);

const a = prove('change/flaky-a', make('change/flaky-a', 'docs/a.md'), {STUB_ALONE_RC: '0'});
check('A: a flaky-listed row green alone is forgiven and the proof is green', a.status === 0 && /green in \d+s/.test(a.text) && /1 flaky row\(s\) forgiven by name: nodes-probe-not-attached/.test(a.text), a.text);
check('...the proof log names the forgiven row and why', new RegExp(`forgiven ${ROW}: on the flaky list \\(24h: health: red in the full run[^\\n]*green alone on this tree`).test(a.text), a.text);
check('...it was re-run alone, by name', runs().filter((r) => r === ROW).length === 1, JSON.stringify(runs()));
const b = prove('change/flaky-b', make('change/flaky-b', 'docs/b.md'), {STUB_ALONE_RC: '1'});
check('B: red alone, its module untouched: forgiven, green', b.status === 0 && new RegExp(`forgiven ${ROW}: on the flaky list \\(24h\\), red alone, and the branch touches none of its modules \\(nodes\\)`).test(b.text), b.text);
const c = prove('change/flaky-c', make('change/flaky-c', 'lua/core/nodes.lua'), {STUB_ALONE_RC: '1'});
check('C: red alone and the branch touches its module: charged, red', c.status !== 0 && new RegExp(`charged ${ROW}: red alone, and the branch touches its module nodes`).test(c.text) && /RED in \d+s/.test(c.text), c.text);
const before = runs().length;
const d = prove('change/flaky-d', make('change/flaky-d', 'docs/d.md'), {STUB_ROW: 'some-other-row', STUB_ALONE_RC: '0'});
check('D: a red row not on the flaky list is charged as before, and nothing is re-run', d.status !== 0 && /RED in \d+s/.test(d.text) && runs().length === before, d.text);
const history = JSON.parse(spawnSync(process.execPath, [CLI, 'history', '--proves', '--json', '--limit', '50', '--repo', CANONICAL], {encoding: 'utf8', env: ENV}).stdout || '[]');
const ofA = history.find((rec) => rec.branch === 'change/flaky-a');
check('the green record of A names what it forgave', ofA && ofA.verdict === 'green' && Array.isArray(ofA.forgiven) && ofA.forgiven[0].name === ROW, JSON.stringify(ofA));

});
