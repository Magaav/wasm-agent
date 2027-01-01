#!/usr/bin/env node
// EVERY PROOF LEAVES A RECORD (mission every-proof-leaves-a-record, 02/12).
//
// The queue's proof records are read by a person asking whether a speed fix worked, and by nothing else - so they are
// judged here, on a real repository with real processes and a stub ship-check: the stub answers a plan, writes the
// artifacts a live run leaves (the fast result file, the phase seconds, the charged names) and prints the lines
// ship-check prints, so the record is built from the same facts a live prove builds it from.
//
//   1. a green prove, a red prove and a prove whose process is KILLED each leave exactly one record, with the right
//      verdict - and the killed one is written by the next reader that finds the started record with no end;
//   2. an unwritable record path changes neither the verdict nor the exit code (one stderr line, by name);
//   3. a row this branch's own diff adds or touches, classified "already red on main", is NOT green: it is named;
//   4. status prints the two windows from a fixture of records, and history --proves prints them as a table.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawn, spawnSync} from 'node:child_process';
import {DatabaseSync} from 'node:sqlite';
import {fileURLToPath} from 'node:url';
import {doorProofRows, proofRecords, proofRecordLine, proofWindows, proofStatusLine} from './lib/proof-records.mjs';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const CLI = path.join(REPO, 'scripts', 'landing-queue.mjs');
const SESSION = '11111111-2222-3333-4444-555555555555';
const WORK = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-proof-records-'));
const ORIGIN = path.join(WORK, 'origin.git');
const CANONICAL = path.join(WORK, 'canonical');
const SIDE = path.join(WORK, 'side');
const LEDGER = path.join(WORK, 'ledger.db');
const HOME_DIR = path.join(WORK, 'home');
const ITEMS = path.join(CANONICAL, '.git', 'wa-factory', 'items.tsv');
const eventSink = path.join(WORK, 'wa-event'), eventArgs = path.join(WORK, 'events.jsonl');
fs.writeFileSync(eventSink, `#!/usr/bin/env node
require('node:fs').appendFileSync(${JSON.stringify(eventArgs)}, JSON.stringify(process.argv.slice(2))+'\\n');
`, {mode: 0o755});
const ENV = {...process.env, WA_LANDING_QUEUE_LEDGER: LEDGER, WA_LANDING_FIXTURE: '1', WASM_AGENT_HOME: HOME_DIR,
  WA_FACTORY_EVENT_BIN: eventSink,
  WA_PROVE_SLOTS: '2', WA_LANDING_STATIC_DOOR: '0'};
for (const name of ['WASM_AGENT_SESSION_ID', 'WA_SESSION_ID', 'WA_LANDING_QUEUE_DIR', 'WA_PROOF_RECORDS',
  'WASM_AGENT_IN_TURN', 'WASM_AGENT_PROVENANCE', 'WASM_AGENT_DB']) delete ENV[name];
// THE CALLER'S SHIP IS NOT THIS ROW'S (Fable 02/12 17:44Z, and measured on scripts/test-base-verdict.sh in the same
// proof): a prover exports WA_SHIP_BASE/WA_SHIP_RESULT/WA_SHIP_FAILED/WA_SHIP_PHASES for its own ship check, and this
// row's stub ship writes whichever of them it is handed - inheriting them would aim the fixture's run at the CALLER's
// files. Whatever spawns the stub must set what it wants it to see; nothing here reads the operator's tree.
for (const name of ['WA_SHIP_BASE', 'WA_SHIP_DIFF_BASE', 'WA_SHIP_RESULT', 'WA_SHIP_FAILED', 'WA_SHIP_PHASES',
  'WA_MISSIONS_ROOT', 'WA_FAST_FAILED_DIR']) delete ENV[name];

let passed = 0;
function check(name, condition, detail = '') {
  if (!condition) {
    console.error(`FAIL ${name}${detail ? `: ${detail}` : ''}`);
    process.exitCode = 1;
    throw new Error(`check failed: ${name}`);
  }
  passed += 1;
  console.log(`ok - ${name}`);
}
const git = (cwd, ...args) => {
  const r = spawnSync('git', ['-C', cwd, ...args], {encoding: 'utf8'});
  if (r.status !== 0) throw new Error(`git ${args.join(' ')} in ${cwd}: ${r.stderr || r.stdout}`);
  return String(r.stdout || '');
};
const q = (args, env = {}) => spawnSync(process.execPath, [CLI, ...args, '--repo', CANONICAL],
  {encoding: 'utf8', env: {...ENV, ...env}, timeout: 180000});
const qJson = args => {
  const result = q([...args, '--json']);
  if (result.status !== 0) throw new Error(`landing-queue ${args.join(' ')} failed: ${result.stderr}`);
  return JSON.parse(result.stdout);
};
const recordsOf = branch => proofRecords(fs.existsSync(ITEMS) ? fs.readFileSync(ITEMS, 'utf8') : '').filter(r => r.branch === branch);

// THE STUB IS THE CHECK: it prints what scripts/ship-check.sh prints and leaves what a live run leaves.
const STUB = `#!/usr/bin/env bash
if [ "\${1:-}" = --plan ]; then echo "plan \${STUB_PLAN:-narrow 1 row(s)}"; exit 0; fi
if [ -n "\${WA_SHIP_PHASES:-}" ]; then printf '{"select":1,"run":42,"main":0}' > "\$WA_SHIP_PHASES"; fi
if [ -n "\${WA_SHIP_RESULT:-}" ]; then
  printf '%s' '{"schema":1,"runner":"scripts/fast.sh","env":{"commit":"stub"},"summary":{"checks":2,"passed":2,"failed":0,"skipped":0,"ok":true,"verdict":"fast path ok","exit_code":0,"elapsed_seconds":42},"checks":[{"name":"scripts/test-one.lua","section":"lua","status":"pass","ms":21000,"environment":false,"first_error":""},{"name":"instructions","section":"checks","status":"pass","ms":9000,"environment":false,"first_error":""}]}' > "\$WA_SHIP_RESULT"
fi
echo "ship-check: 1 Lua row(s) + core rows, 1 of 160 checks for 1 changed path(s)"
lua_rows=1
if [ "\${STUB_MODE:-green}" = fallback ]; then
  echo "fast: NOT NARROWED - the whole suite runs: a changed path has no row list that covers it" >&2
  lua_rows=140
else
  echo "fast: narrowed by the landing plan (\${WA_FAST_ROWS:-no-rows-file}): 1 of 140 Lua rows; the never-dropped core rows are included, and every contract check below still runs"
fi
echo "fast: build times, measured in this run (1 build(s), slowest first; no gate - ARCHITECTURE.md, 'Modules over the monolith')"
echo "fast:   crate     wa-core   3.5s   4 unit(s) compiled"
case "\${STUB_MODE:-green}" in
  # Stop with the reclaimed slot instead of leaving a 120-second orphan after SIGKILL.
  sleep) while [ -e "$STUB_SLOT" ] && [ "$SECONDS" -lt 120 ]; do sleep 0.1; done; exit 0 ;;
  red) printf 'lua\\tscripts/test-red-row.lua\\n' >> "\${WA_SHIP_FAILED:-/dev/null}"
       echo "SHIP-FAIL scripts/test-red-row.lua (red twice here, green twice on main)"
       echo "fast path FAILED (1 of 2 checks, 0 skipped, 42s)"; exit 1 ;;
  ownrow) echo "ship-check: already red on main, not this branch's: scripts/test-own-row.lua (recorded in \${STUB_ITEMS:-items.tsv})" ;;
  owncheck) echo "ship-check: already red on main, not this branch's: own-check (recorded in \${STUB_ITEMS:-items.tsv})" ;;
  flakygreen)
    printf '%s\\tflaky\\t%s\\tmixed on confirmation (here2 green, main2 red)\\t%s\\n' "$(date -u +%s)" scripts/test-own-flaky.lua "$(git rev-parse HEAD | cut -c1-12)" >> "\${STUB_ITEMS:-/dev/null}"
    echo "ship-check: flaky, not charged: scripts/test-own-flaky.lua (recorded in \${STUB_ITEMS:-items.tsv})" ;;
  env3) echo "ship-check: environment differs from main-health: red in this prove and GREEN there on $(git rev-parse HEAD | cut -c1-12): own-check"
        echo "SHIP-FAIL own-check (environment differs: red in this prove, GREEN in main-health on $(git rev-parse HEAD | cut -c1-12))"
        echo "fast path FAILED (1 of 2 checks, 0 skipped, 42s)"; exit 3 ;;
esac
echo "fast: lua $lua_rows/$lua_rows passed (0 excluded: scripts/fast-path.exclude)"
echo "fast path ok (2 checks, 0 skipped, 42s)"
exit 0
`;

function fixture() {
  fs.mkdirSync(HOME_DIR, {recursive: true});
  spawnSync('git', ['init', '-q', '--bare', ORIGIN]);
  fs.mkdirSync(CANONICAL, {recursive: true});
  git(CANONICAL, 'init', '-q', '-b', 'main');
  git(CANONICAL, 'config', 'user.name', 'Proof Records Fixture');
  git(CANONICAL, 'config', 'user.email', 'proof-records@localhost');
  for (const dir of ['lua/core', 'docs', 'scripts']) fs.mkdirSync(path.join(CANONICAL, dir), {recursive: true});
  fs.writeFileSync(path.join(CANONICAL, 'lua/core/x.lua'), 'return 1\n');
  fs.writeFileSync(path.join(CANONICAL, 'docs/a.md'), '# a\n');
  fs.writeFileSync(path.join(CANONICAL, 'scripts/ship-check.sh'), STUB);
  fs.chmodSync(path.join(CANONICAL, 'scripts/ship-check.sh'), 0o755);
  // ONE CHECK LINE, so "a check is a row too" (Fable 02/12 12:22Z) can be judged: the fallback half of the check map is
  // scripts/fast.sh's own `check <name> <runner> <path>` lines, which a fixture without scripts/lib/fast-rows.sh gets.
  fs.writeFileSync(path.join(CANONICAL, 'scripts/fast.sh'), '#!/usr/bin/env bash\ncheck own-check bash scripts/test-own-check.sh\ncheck other-check node scripts/test-other-check.mjs\n');
  fs.writeFileSync(path.join(CANONICAL, 'scripts/test-own-check.sh'), '#!/usr/bin/env bash\nexit 0\n');
  fs.writeFileSync(path.join(CANONICAL, 'scripts/test-other-check.mjs'), 'process.exit(0);\n');
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', 'base');
  git(CANONICAL, 'remote', 'add', 'origin', ORIGIN);
  git(CANONICAL, 'push', '-q', 'origin', 'main');
  git(ORIGIN, 'symbolic-ref', 'HEAD', 'refs/heads/main');
  spawnSync('git', ['clone', '-q', ORIGIN, SIDE]);
  git(SIDE, 'config', 'user.name', 'Proof Records Fixture');
  git(SIDE, 'config', 'user.email', 'proof-records@localhost');
  const db = new DatabaseSync(LEDGER);
  db.exec('CREATE TABLE sessions(id TEXT PRIMARY KEY, started_at REAL, ended_at REAL, updated_at REAL);');
  const now = Math.floor(Date.now() / 1000);
  db.prepare('INSERT INTO sessions VALUES(?,?,?,?)').run(SESSION, now - 60, null, now);
  db.close();
}
// A branch with one committed change, and a worktree that holds it (prove refuses a tip that is not checked out).
function branchWith(name, file, content) {
  git(CANONICAL, 'checkout', '-q', '-b', name, 'main');
  fs.mkdirSync(path.dirname(path.join(CANONICAL, file)), {recursive: true});
  fs.writeFileSync(path.join(CANONICAL, file), content);
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', `${name}: ${file}`);
  git(CANONICAL, 'checkout', '-q', 'main');
  const tree = path.join(WORK, 'tree-' + name.replace(/[^a-z0-9]+/gi, '-'));
  git(CANONICAL, 'worktree', 'add', '-q', tree, name);
  return tree;
}
const prove = (name, tree, env = {}) => q(['prove', '--branch', name, '--worktree', tree, '--owner', SESSION], env);

const recent = [{sha: 'a', verdict: 'red', seconds: 0, red: ['x']},
  {sha: 'b', seconds: 27}, {sha: 'a', verdict: 'green', seconds: 99}];
const projected = doorProofRows(recent, 'a');
check('door preserves the newest verdict, including red, and only durations for other records',
  projected[0] === recent[0] && JSON.stringify(projected.slice(1)) === '[{"seconds":27},{"seconds":99}]');
check('missing SHA never borrows a verdict', doorProofRows(recent, 'c').every(row => !row.verdict));

fixture();

// ---- 1. green, red and killed: three ends, three records ---------------------------------------------------------
const greenTree = branchWith('change/green-proof', 'lua/core/green.lua', 'return 2\n');
const greenBase = git(CANONICAL, 'rev-parse', 'origin/main').trim();
const green = prove('change/green-proof', greenTree);
check('a green prove ends green', green.status === 0, green.stdout + green.stderr);
const greenRecords = recordsOf('change/green-proof');
check('a green prove leaves exactly one record', greenRecords.length === 1, JSON.stringify(greenRecords.map(r => r.verdict)));
const greenRecord = greenRecords[0];
check('the record says green, for the tree and the base it proved', greenRecord.verdict === 'green'
  && greenRecord.sha === git(CANONICAL, 'rev-parse', 'change/green-proof').trim() && greenRecord.base === greenBase,
  `${greenRecord.verdict} ${greenRecord.sha} ${greenRecord.base} base ${greenBase}`);
check('...with its own clock, slot and load', greenRecord.started_at > 0 && greenRecord.ended_at >= greenRecord.started_at
  && greenRecord.seconds >= 0 && greenRecord.slot === 1 && typeof greenRecord.load === 'number', JSON.stringify(greenRecord));
check('...what the plan selected of what exists (rows and checks)', greenRecord.narrowed === true
  && greenRecord.rows_selected === 1 && greenRecord.rows_total === 140
  && greenRecord.checks_selected === 1 && greenRecord.checks_total === 160, JSON.stringify(greenRecord));
check('...the phase seconds the check wrote', greenRecord.phases && greenRecord.phases.run === 42, JSON.stringify(greenRecord.phases));
check('...and the seconds of the checks against the seconds of the Lua rows, from the runner\'s own result file',
  greenRecord.run && greenRecord.run.lua_ms === 21000 && greenRecord.run.checks_ms === 9000
  && greenRecord.run.wall_s === 42 && greenRecord.run.compiles_s === 3.5, JSON.stringify(greenRecord.run));

check('a normal narrow prove records matching planned and actual scopes without a fallback reason',
  greenRecord.planned_scope === 'plan narrow 1 row(s)' && greenRecord.actual_scope === 'narrow'
  && greenRecord.fallback_reason === null, JSON.stringify(greenRecord));

const fallbackTree = branchWith('change/fallback-proof', 'lua/core/fallback.lua', 'return 2\n');
const fallback = prove('change/fallback-proof', fallbackTree, {STUB_MODE: 'fallback'});
const [fallbackRecord] = recordsOf('change/fallback-proof');
const fallbackReason = 'a changed path has no row list that covers it';
check('a fast fallback preserves the planned scope but records the full Lua scope and exact reason', fallback.status === 0
  && fallbackRecord?.planned_scope === 'plan narrow 1 row(s)' && fallbackRecord.actual_scope === 'full'
  && fallbackRecord.narrowed === false && fallbackRecord.fallback_reason === fallbackReason
  && fallbackRecord.rows_selected === 140 && fallbackRecord.rows_total === 140,
  JSON.stringify(fallbackRecord) || fallback.stdout + fallback.stderr);
const fallbackTable = q(['history', '--proves', '--limit', '10']);
check('proof history shows the fallback and the original plan',
  fallbackTable.stdout.split('\n').some(line => line.includes('change/fallback-proof')
    && line.includes('140/140') && line.includes('fallback from plan narrow 1 row(s): ' + fallbackReason)), fallbackTable.stdout);

const redTree = branchWith('change/red-proof', 'lua/core/red.lua', 'return 3\n');
const red = prove('change/red-proof', redTree, {STUB_MODE: 'red'});
check('a red prove exits 1', red.status === 1, red.stdout + red.stderr);
const redRecords = recordsOf('change/red-proof');
check('a red prove leaves exactly one record, red, naming the first red row',
  redRecords.length === 1 && redRecords[0].verdict === 'red' && redRecords[0].red[0] === 'scripts/test-red-row.lua',
  JSON.stringify(redRecords));

// THE PROOF THAT NOBODY SAW END: killed inside its run, so the record is written by the next reader.
const killTree = branchWith('change/killed-proof', 'lua/core/killed.lua', 'return 4\n');
const doomed = spawn(process.execPath, [CLI, 'prove', '--branch', 'change/killed-proof', '--worktree', killTree, '--owner', SESSION, '--repo', CANONICAL],
  {env: {...ENV, STUB_MODE: 'sleep', WA_FACTORY_PROOF_ATTEMPT: 'interrupted-attempt',
    STUB_SLOT: path.join(CANONICAL, '.git', 'wa-factory', 'prove-slots', 'slot-1.json')}});
let doomedOut = '';
doomed.stdout.on('data', chunk => { doomedOut += String(chunk); });
doomed.stderr.on('data', chunk => { doomedOut += String(chunk); });
const slotFile = path.join(CANONICAL, '.git', 'wa-factory', 'prove-slots', 'slot-1.json');
const deadline = Date.now() + 60000;
let started = null;
while (Date.now() < deadline) {
  try { const fact = JSON.parse(fs.readFileSync(slotFile, 'utf8')); if (fact.base && fact.tree) { started = fact; break; } } catch {}
  await new Promise(resolve => setTimeout(resolve, 100));
}
check('a prove writes a started record before it runs the check', Boolean(started), doomedOut + ' ' + slotFile);
doomed.kill('SIGKILL');
await new Promise(resolve => doomed.on('close', resolve));
check('a killed prove writes no record of its own', recordsOf('change/killed-proof').length === 0, JSON.stringify(recordsOf('change/killed-proof')));
const afterKill = q(['status']);
check('the next status records the killed prove as died, with what its started record proves',
  /proof died without an end record: change\/killed-proof at [0-9a-f]{12}/.test(afterKill.stdout), afterKill.stdout + afterKill.stderr);
const killedRecords = recordsOf('change/killed-proof');
const recovered = fs.readFileSync(eventArgs,'utf8').trim().split('\n').map(line => JSON.parse(line))
  .filter(args => args.includes('proof.died') && args.includes('change/killed-proof'));
const receipt = recovered.length === 1 && JSON.parse(recovered[0][recovered[0].indexOf('--proof') + 1]);
check('recovery publishes the killed proof to the original session and attempt', receipt && receipt.owner === SESSION
  && receipt.attempt === 'interrupted-attempt' && receipt.recorded && recovered[0].includes(started.tree), JSON.stringify(recovered));

check('...exactly one record, verdict died, naming the dead pid', killedRecords.length === 1
  && killedRecords[0].verdict === 'died' && /no end record: pid \d+ is gone/.test(killedRecords[0].why)
  && killedRecords[0].sha === started.tree && killedRecords[0].base === started.base, JSON.stringify(killedRecords));
check('...and the started record is cleared, so it is never recorded twice', !fs.existsSync(slotFile), slotFile);
check('the died record reaches the status line', /died 1/.test(q(['status']).stdout), q(['status']).stdout);

// ---- 2. an unwritable record path changes nothing but a line on stderr ------------------------------------------
const unwritableTree = branchWith('change/unwritable-proof', 'lua/core/unwritable.lua', 'return 5\n');
const unwritable = prove('change/unwritable-proof', unwritableTree, {WA_PROOF_RECORDS: '/proc/wa-proof-records/none/items.tsv'});
check('an unwritable record path leaves the verdict and the exit code alone', unwritable.status === 0 && /green in \d+s/.test(unwritable.stdout),
  `exit ${unwritable.status}: ${unwritable.stdout}${unwritable.stderr}`);
check('...and says so once, by name, on stderr', (unwritable.stderr.match(/proof record NOT written/g) || []).length === 1
  && /\/proc\/wa-proof-records\/none\/items\.tsv/.test(unwritable.stderr), unwritable.stderr);

// ---- 3. Fable's rule: a row this branch's own diff touches is not judged by "already red on main" ---------------
const ownTree = branchWith('change/own-row', 'scripts/test-own-row.lua', '-- the branch adds this row\n');
const ownBase = git(CANONICAL, 'rev-parse', 'origin/main').trim().slice(0, 12);
fs.mkdirSync(path.dirname(ITEMS), {recursive: true});
fs.appendFileSync(ITEMS, `${Math.floor(Date.now() / 1000)}\tmain-red\tscripts/test-own-row.lua\t${ownBase}\n`);
const own = prove('change/own-row', ownTree, {STUB_MODE: 'ownrow', STUB_ITEMS: ITEMS});
check('a row the branch\'s own diff touches, called "already red on main", is not green', own.status === 1
  && /own row not judged \(scripts\/test-own-row\.lua\)/.test(own.stdout), own.stdout + own.stderr);
const ownRecords = recordsOf('change/own-row');
check('...the record says red, why, and names the row', ownRecords.length === 1 && ownRecords[0].verdict === 'red'
  && ownRecords[0].why === 'own row not judged' && ownRecords[0].own_row[0] === 'scripts/test-own-row.lua', JSON.stringify(ownRecords));
check('...and it is not recorded as a proof the landing may skip its retest on', !q(['status', '--json']).stdout.includes('"change/own-row"')
  || !/own-row.*proven/.test(q(['history', '--limit', '40']).stdout), 'a worker-proven row was written for an own-row refusal');

// ---- 3b. FABLE'S CUT (02/12 12:22Z): "flaky" alone is not a refusal --------------------------------------------
// A row that failed in the run and PASSED when re-run alone on this tree was judged (green, alone). It stays "flaky, not
// charged", and a 50-row plan under load must not go red on one timing flake.
const flakyTree = branchWith('change/flaky-alone', 'scripts/test-own-flaky.lua', '-- a timing row the branch touches\n');
const flaky = prove('change/flaky-alone', flakyTree, {STUB_MODE: 'flakygreen', STUB_ITEMS: ITEMS});
check('a flaky row that passed alone on this tree does not block a proof', flaky.status === 0, flaky.stdout + flaky.stderr);
const flakyRecords = recordsOf('change/flaky-alone');
check('...the record is green, the row is named as judged alone, and nothing is listed as unjudged',
  flakyRecords.length === 1 && flakyRecords[0].verdict === 'green'
  && flakyRecords[0].flaky_green_alone.includes('scripts/test-own-flaky.lua') && flakyRecords[0].not_judged.length === 0,
  JSON.stringify(flakyRecords[0] && {verdict: flakyRecords[0].verdict, judged: flakyRecords[0].flaky_green_alone, not_judged: flakyRecords[0].not_judged}));

// ---- 3c. A CHECK IS A ROW TOO: an own check classified red-on-main blocks, by name -------------------------------
const checkTree = branchWith('change/own-check', 'scripts/test-own-check.sh', '#!/usr/bin/env bash\nexit 0  # changed by the branch\n');
const ownCheck = prove('change/own-check', checkTree, {STUB_MODE: 'owncheck', STUB_ITEMS: ITEMS});
check('a check this diff reaches, classified "already red on main", is not green - and it is named',
  ownCheck.status === 1 && /own row not judged \(own-check\)/.test(ownCheck.stdout), ownCheck.stdout + ownCheck.stderr);
const ownCheckRecords = recordsOf('change/own-check');
check('...the record says red, why, and names the check', ownCheckRecords.length === 1 && ownCheckRecords[0].verdict === 'red'
  && ownCheckRecords[0].own_row[0] === 'own-check', JSON.stringify(ownCheckRecords));

// ---- 3d. ONE VERDICT FOR THE SAME CASE (coordination with prove-environment-sees-what-health-sees) --------------
// Its rule fires FIRST, inside scripts/ship-check.sh: a row red in this prove and GREEN in main-health on the same
// commit is reclassified before any "already red on main" line is written, and the check exits 3. This prover then
// records "died" (no verdict on the branch) and spends NO round - so the same physical case is never counted twice.
const envTree = branchWith('change/env-verdict', 'scripts/test-other-check.mjs', 'process.exit(0);  // changed by the branch\n');
const env = prove('change/env-verdict', envTree, {STUB_MODE: 'env3', STUB_ITEMS: ITEMS});
check('the environment verdict is "no verdict", not a charge against the branch', env.status === 75, `exit ${env.status}: ${env.stdout}${env.stderr}`);
const envRecords = recordsOf('change/env-verdict');
check("...its record is died and names the check's own line", envRecords.length === 1 && envRecords[0].verdict === 'died'
  && /environment differs from main-health/.test(envRecords[0].why), JSON.stringify(envRecords));
const envRounds = qJson(['history', '--limit', '80']).filter(row => row.action === 'worker-refused' && /change\/env-verdict/.test(String(row.detail || '')));
check('...and it spends no round: the rule that fires first is the only one that counts', envRounds.length === 0, JSON.stringify(envRounds));
const redRounds = qJson(['history', '--limit', '80']).filter(row => row.action === 'worker-refused' && /change\/red-proof/.test(String(row.detail || '')));
check('...while a red prove spends exactly one', redRounds.length === 1, JSON.stringify(redRounds));

// ---- 4. status prints the two windows; history --proves prints the table -----------------------------------------
fs.writeFileSync(ITEMS, '');
const nowS = Math.floor(Date.now() / 1000);
for (const fact of [
  {at: nowS - 3600, seconds: 100, narrowed: true, verdict: 'green', branch: 'change/recent-a'},
  {at: nowS - 7200, seconds: 300, narrowed: true, verdict: 'died', why: 'no end record: pid 1 is gone', branch: 'change/recent-b'},
  {at: nowS - 30 * 3600, seconds: 900, narrowed: false, verdict: 'green', branch: 'change/before-a'},
  {at: nowS - 40 * 3600, seconds: 1000, narrowed: false, verdict: 'green', branch: 'change/before-b'},
]) fs.appendFileSync(ITEMS, proofRecordLine({...fact, ended_at: fact.at, sha: 'a'.repeat(40), mission: 'fixture'}));
const status = q(['status']);
check('status prints the two windows from the records', /proofs \(24 h\): 2 \(24 h before: 2\)/.test(status.stdout)
  && /median 300 s \(24 h before: 1000 s\)/.test(status.stdout) && /narrowed 100% \(24 h before: 0%\)/.test(status.stdout)
  && /died 1 \(24 h before: 0\) - RED/.test(status.stdout) && /worst 300 s \(24 h before: 1000 s\)/.test(status.stdout), status.stdout + status.stderr);
check('...and the same windows appear in --json', (() => {
  const state = JSON.parse(q(['status', '--json']).stdout);
  return state.proofs && state.proofs.current.proofs === 2 && state.proofs.previous.proofs === 2
    && state.proofs.current.median_s === 300 && state.proofs.previous.median_s === 1000;
})(), q(['status', '--json']).stdout.slice(0, 400));
const table = q(['history', '--proves', '--limit', '2']);
check('history --proves prints the last N records as a table, newest first', /at \(UTC\).*verdict.*total/.test(table.stdout)
  && table.stdout.includes('change/recent-a') && table.stdout.includes('change/recent-b')
  && table.stdout.indexOf('change/recent-a') < table.stdout.indexOf('change/recent-b')
  && !table.stdout.includes('change/before-a'), table.stdout);
check('...and the table says what the record cost and what it ran', /100s\s+yes/.test(table.stdout) && /died/.test(table.stdout), table.stdout);

fs.rmSync(WORK, {recursive: true, force: true});
console.log(`proof records: ${passed} check(s) passed`);
