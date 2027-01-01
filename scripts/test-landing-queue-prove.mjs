#!/usr/bin/env node
// The worker is the prover: `prove` merges the main a branch would land on into the branch, runs the ship check
// for the branch's own plan in the WORKER tree at low priority, records the proof for that tree, and hands a red
// back with its rounds; the landing that follows holds the lease for the merge and the push only. This row is that
// whole contract, moved here verbatim from the one file its cases shared (origin/main 73f94e74e).
//
// Row: `check landing-queue-prove node scripts/test-landing-queue-prove.mjs` (scripts/fast.sh). Its own fixture
// repository, ledger and home (scripts/lib/landing-queue-fixture.mjs), so it runs beside the other rows.
import fs from 'node:fs';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {DatabaseSync} from 'node:sqlite';
import {createQueueFixture, detachUnderWaCli} from './lib/landing-queue-fixture.mjs';
import {parseChanged, NOT_SOURCE} from './parse-check.mjs';

await detachUnderWaCli(import.meta.url);
const fx = createQueueFixture({part: 'prove'});
const {CLI, WORK, CANONICAL, SIDE, ENV, SESSION, OTHER, LEDGER, check, git, q, qJson, rowIdOf, lander, fixture, branch} = fx;

  // THE WORKER IS THE PROVER (lease-is-seconds, Fable 01/12). Measured on this node (landing-queue log #280-#296): 10
// of 12 landings held the lease 223-1522 s, median 325 s, because the merged tree's checks ran ON the lease. So the
// proof moves to the worker's own tree, as a command: `prove` merges the main the branch would land on into the
// branch (job 1a), runs the ship check for its plan there at low priority (job 1b), hands the failing rows back with
// the rounds counted (job 1c), or records the proof for the merged tree (job 1d). The landing that follows holds the
// lease for the merge and the push only (job 2); a proof that no longer covers the tree - a commit after it, or main
// moved since - never counts, and the tree is re-proven OFF the lease, for what moved (jobs 3 and 4).
async function proveLane() {
  for (let i = 0; i < 90 && qJson(['status']).verdict !== 'free'; i++) await new Promise(r => setTimeout(r, 1000));
  git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  // Another lander's move of main: SIDE is caught up first, because a landing in this block has moved origin/main.
  const moveMain = (file, content, message) => {
    try { git(SIDE, 'pull', '-q', '--ff-only', 'origin', 'main'); } catch {}
    fs.mkdirSync(path.dirname(path.join(SIDE, file)), {recursive: true});
    fs.writeFileSync(path.join(SIDE, file), content);
    git(SIDE, 'add', '-A');
    git(SIDE, 'commit', '-q', '-m', message);
    git(SIDE, 'push', '-q', 'origin', 'main');
    // The canonical checkout follows origin/main before a landing, as every other case in this file does: an
    // acquire refuses a canonical tree that is behind it (recoverUnpushed, 'diverged').
    git(CANONICAL, 'pull', '-q', '--ff-only', 'origin', 'main');
  };
  const STUB = '#!/usr/bin/env bash\nif [ "${1:-}" = --plan ]; then echo "$PWD" >> "${STUB_SHIP_PLANS:-/dev/null}"; echo "plan ${STUB_PLAN:-narrow 1 row(s)}"; exit 0; fi\necho "$PWD" >> "${STUB_SHIP_RUNS:-/dev/null}"\necho "${WA_SHIP_BASE_NAME:-}" >> "${STUB_SHIP_BASES:-/dev/null}"\nif [ "${STUB_PROVE_RED:-0}" = 1 ]; then printf "lua\\tscripts/test-prove-red.lua\\n" >> "${WA_SHIP_FAILED:-/dev/null}"; echo "FAIL scripts/test-prove-red.lua"; exit 1; fi\necho "stub ship-check green"; exit 0\n';
  const prove = (name, tree, env = {}) => spawnSync(process.execPath, [CLI, 'prove', '--branch', name, '--worktree', tree, '--owner', SESSION, '--repo', CANONICAL],
    {encoding: 'utf8', env: {...ENV, ...env}, timeout: 180000});
  const runsOf = file => (fs.existsSync(file) ? fs.readFileSync(file, 'utf8').trim().split('\n').filter(Boolean) : []);

  // A FILE THAT DOES NOT PARSE IS REFUSED IN SECONDS, BEFORE ANYTHING IS QUEUED (mission prove-request-parses-first,
  // Fable 02/12 16:10Z): a "\n" escape that had become a real newline in lua/core/services_cli.lua:282 reached a
  // 15-minute proof, and nothing between that commit and the proof had parsed a single file of the branch (stack-2,
  // 16:05Z). Each case below is a branch of the fixture that ADDS a file its own parser rejects - and carries the stub
  // ship check, so the only thing between it and a proof is the parse gate. The answer names the file AND its line,
  // the branch tip is not merged, no ship check runs, and no proof row is recorded for it.
  const PARSE_CASES = [
    ['lua', 'lua/core/broken.lua', 'local x = 1\nlocal y = "a\nb"\nreturn x\n', 2],
    ['sh', 'scripts/broken.sh', 'if true; then\n  echo hi\n', null],
    ['mjs', 'scripts/broken.mjs', 'const a = ;\n', 1],
    ['json', 'scripts/broken.json', '{\n  "a": 1,\n  "b": ,\n}\n', 3],
  ];
  // A branch of the fixture with one file of the case's own, and the stub plan every proof in this row runs.
  const withStub = (name, file, content, message) => {
    git(CANONICAL, 'checkout', '-q', '-b', name, 'main');
    fs.mkdirSync(path.dirname(path.join(CANONICAL, file)), {recursive: true});
    fs.writeFileSync(path.join(CANONICAL, file), content);
    fs.writeFileSync(path.join(CANONICAL, 'scripts', 'ship-check.sh'), STUB);
    git(CANONICAL, 'add', '-A');
    git(CANONICAL, 'commit', '-q', '-m', message);
    git(CANONICAL, 'checkout', '-q', 'main');
  };
  const recorded = name => qJson(['history', '--limit', '120']).some(e => {
    try { return JSON.parse(e.detail).branch === name; } catch { return false; }
  });
  for (const [label, file, content, line] of PARSE_CASES) {
    const name = 'change/parse-' + label;
    withStub(name, file, content, name + ': a file that does not parse');
    const tree = path.join(WORK, 'worker-tree-parse-' + label);
    git(CANONICAL, 'worktree', 'add', '-q', tree, name);
    const tip = git(CANONICAL, 'rev-parse', name).trim();
    const shipped = path.join(WORK, 'parse-runs-' + label);
    const refused = prove(name, tree, {STUB_SHIP_RUNS: shipped});
    const said = refused.stdout + refused.stderr;
    const quoted = file.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const named = new RegExp('refused\\(does_not_parse: ' + quoted + ':' + (line === null ? '\\d+' : line) + '\\)').test(said);
    check('a ' + label + ' file that does not parse is refused as refused(does_not_parse: ' + file + ':' + (line === null ? '<line>' : line) + ')',
      refused.status === 75 && named && /Nothing was merged, proven, enqueued or pushed/.test(said), said);
    check('...and nothing was merged, queued or proven for ' + name,
      git(CANONICAL, 'rev-parse', name).trim() === tip && runsOf(shipped).length === 0 && !recorded(name), said);
  }

  // The branch's structural rows report BEFORE a slot is occupied, even though none can
  // settle the verdict: both findings and checker errors must leave the ship check in charge.
  const early = 'change/structural';
  withStub(early, 'scripts/new-file.sh', 'true\n', 'fixture: new script');
  const earlyTree = path.join(WORK, 'worker-tree-structural');
  git(CANONICAL, 'worktree', 'add', '-q', earlyTree, early);
  const slots = path.join(CANONICAL, '.git', 'wa-factory', 'prove-slots');
  for (const [file, status] of [['test-factory-locks', 1], ['check-module-map', 1], ['test-orphan-tests', 2]]) {
    fs.writeFileSync(path.join(earlyTree, 'scripts', file + '.mjs'), `import fs from 'node:fs';
      const slots = ${JSON.stringify(slots)};
      const taken = fs.existsSync(slots) && fs.readdirSync(slots).some(f => f.startsWith('slot-'));
      console.error(taken ? 'too late' : 'FAIL before slot: ${file}');
      process.exitCode = ${status};\n`);
  }
  git(earlyTree, 'add', '-A');
  git(earlyTree, 'commit', '-q', '-m', 'fixture: structural findings');
  const earlyRuns = path.join(WORK, 'structural-runs');
  const advised = prove(early, earlyTree, {STUB_SHIP_RUNS: earlyRuns});
  check('structural feedback before taking a prove slot is advisory, including checker errors',
    advised.status === 0 && runsOf(earlyRuns).length === 1 && /advisory/.test(advised.stderr)
    && ['factory-locks', 'module-map', 'orphan-tests'].every(name => advised.stderr.includes(`FAIL before slot: ${name === 'module-map' ? 'check' : 'test'}-${name}`)),
    advised.stdout + advised.stderr);

  // A BRANCH THAT PARSES IS PROVEN AS TODAY: the gate says what it judged, with which parsers, in what time.
  withStub('change/parse-green', 'lua/core/parse-green.lua', 'return 7\n', 'change/parse-green: a file that parses');
  const greenTree = path.join(WORK, 'worker-tree-parse-green');
  git(CANONICAL, 'worktree', 'add', '-q', greenTree, 'change/parse-green');
  const greenRuns = path.join(WORK, 'parse-green-runs');
  // Capture the producer's actual argv without touching the operator's event ledger.
  const sink = path.join(WORK, 'event-sink'), outbox = path.join(WORK, 'event-args');
  fs.writeFileSync(sink, `#!/usr/bin/env node
require('node:fs').appendFileSync(${JSON.stringify(outbox)}, JSON.stringify(process.argv.slice(2))+'\\n');
`, {mode: 0o755});
  const proofEvents = () => runsOf(outbox).map(line => JSON.parse(line)).filter(a => a[0] === 'events');
  const eventArg = (args, name) => args[args.indexOf('--' + name) + 1];
  const green = prove('change/parse-green', greenTree, {STUB_SHIP_RUNS: greenRuns, WA_FACTORY_EVENT_BIN: sink, WA_FACTORY_PROOF_ATTEMPT: 'green-one'});
  const sent = proofEvents()[0] || [];
  check('proof owner is not an approval', sent[0] === 'events' && sent[1] === 'record' && eventArg(sent,'kind') === 'factory', JSON.stringify(sent));
  const receipt = JSON.parse(eventArg(sent,'proof') || '{}');
  check('a recorded proof publishes one scoped event for its actual tip', proofEvents().length === 1 && receipt.recorded
    && receipt.owner === SESSION && receipt.attempt === 'green-one' && eventArg(sent,'step') === 'proof.green'
    && eventArg(sent,'sha') === git(greenTree,'rev-parse','HEAD').trim(), JSON.stringify(sent));
  const greenOut = green.stdout + green.stderr;
  check('a branch that parses is proven as today, and its proof runs',
    green.status === 0 && runsOf(greenRuns).length === 1 && /green in \d+s on origin\/main/.test(greenOut), greenOut);
  check('...and the gate says what it judged, with which parsers and in what time',
    /prove change\/parse-green: 2 added or modified file\(s\) of origin\/main\.\.\.change\/parse-green parse \(luac5\.4 -p \/ Lua 5\.4[^,)]*, bash -n\) in [\d.]+ s/.test(greenOut), greenOut);
  // A RENAME IS AN ADD OF THE NEW PATH (amendment 16:24Z): with rename detection on - git's default - a renamed and
  // edited file is reported as R, and R is not in --diff-filter=AM, so the new path was never parsed and a broken line
  // moved into a new name reached the proof. This row makes a REAL rename (asserted) whose new name has a broken line.
  const big = Array.from({length: 20}, (_, i) => 'local v' + (i + 1) + ' = ' + (i + 1)).join('\n') + '\nreturn v1\n';
  moveMain('lua/core/rename-src.lua', big, 'fixture: a lua file big enough for a rename to be detected');
  git(CANONICAL, 'checkout', '-q', '-b', 'change/parse-rename', 'main');
  git(CANONICAL, 'mv', 'lua/core/rename-src.lua', 'lua/core/rename-dst.lua');
  fs.writeFileSync(path.join(CANONICAL, 'lua/core/rename-dst.lua'), big.replace('local v3 = 3', 'local v3 = "unfinished'));
  fs.writeFileSync(path.join(CANONICAL, 'scripts', 'ship-check.sh'), STUB);
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', 'change/parse-rename: a renamed file with a broken line');
  git(CANONICAL, 'checkout', '-q', 'main');
  const asRename = git(CANONICAL, 'diff', '--name-only', '--diff-filter=R', 'origin/main...change/parse-rename').trim();
  const asAdded = git(CANONICAL, 'diff', '--name-only', '--diff-filter=AM', 'origin/main...change/parse-rename').trim();
  check('(the fixture made a real rename: git reports R, and AM alone does not see the new path)',
    /rename-dst/.test(asRename) && !/rename-dst/.test(asAdded), asRename + ' | ' + asAdded);
  const renameTree = path.join(WORK, 'worker-tree-parse-rename');
  git(CANONICAL, 'worktree', 'add', '-q', renameTree, 'change/parse-rename');
  const renameRuns = path.join(WORK, 'parse-rename-runs');
  const renamed = prove('change/parse-rename', renameTree, {STUB_SHIP_RUNS: renameRuns});
  const renamedOut = renamed.stdout + renamed.stderr;
  check('a renamed .lua with a broken line is refused: refused(does_not_parse: lua/core/rename-dst.lua:<line>)',
    renamed.status === 75 && /refused\(does_not_parse: lua\/core\/rename-dst\.lua:\d+\)/.test(renamedOut) && runsOf(renameRuns).length === 0, renamedOut);
  // THE ONE WAY A FILE IS NOT JUDGED (amendment 16:24Z): a name in NOT_SOURCE, with its reason. The list this branch
  // ships is EMPTY - measured, see the comment on it - so the mechanism is proved with a list of the row's own, through
  // the same function prove calls; and prove itself still refuses the same branch, because the real list has no line.
  check('the list this branch ships is empty: no fixture of this tree is broken on purpose',
    NOT_SOURCE.size === 0, JSON.stringify([...NOT_SOURCE]));
  const exempt = parseChanged({repo: CANONICAL, base: 'origin/main', ref: 'change/parse-json',
    notSource: new Map([['scripts/broken.json', 'a fixture a JSON reader must refuse']])});
  check('a listed fixture is not refused, and the answer names it and its reason',
    exempt.ok && exempt.checked.length === 1 && exempt.skipped.length === 1 && exempt.skipped[0].file === 'scripts/broken.json'
      && /a fixture a JSON reader must refuse/.test(exempt.skipped[0].why), JSON.stringify(exempt));
  const stillRefused = prove('change/parse-json', path.join(WORK, 'worker-tree-parse-json'),
    {WA_FACTORY_EVENT_BIN: sink, WA_FACTORY_PROOF_ATTEMPT: 'parse-denied'});
  check('a preflight refusal wakes without fabricating a failed proof', eventArg(proofEvents().at(-1),'step') === 'proof.refused'
    && !JSON.parse(eventArg(proofEvents().at(-1),'proof')).recorded, JSON.stringify(proofEvents()));
  const stillOut = stillRefused.stdout + stillRefused.stderr;
  check('...and prove still refuses that branch: the shipped list is empty and no switch overrides it',
    stillRefused.status === 75 && /refused\(does_not_parse: scripts\/broken\.json:3\)/.test(stillOut), stillOut);
  // (1a, 1b, 1d, 2) A worker proves its branch; the landing then merges and pushes only.
  branch('change/prove', 'scripts/ship-check.sh', STUB);
  const runs = path.join(WORK, 'prove-runs');
  const TREE = path.join(WORK, 'worker-tree-prove');
  git(CANONICAL, 'worktree', 'add', '-q', TREE, 'change/prove');
  moveMain('docs/prove-main.md', '# main moved before the proof\n', 'fixture: main moves before the worker proves');
  const beforeProve = git(CANONICAL, 'rev-parse', 'change/prove').trim();
  const bases = path.join(WORK, 'prove-bases');
  const plans = path.join(WORK, 'prove-plans');
  const proved = prove('change/prove', TREE, {STUB_SHIP_RUNS: runs, STUB_SHIP_BASES: bases, STUB_SHIP_PLANS: plans});
  const provedOut = proved.stdout + proved.stderr;
  check('prove merges the main the branch would land on into the branch (job 1a)',
    proved.status === 0 && /merged origin\/main [0-9a-f]{12} into the branch at [0-9a-f]{12}[^\n]*\(job 1a\)/.test(provedOut)
    && git(CANONICAL, 'rev-parse', 'change/prove').trim() !== beforeProve
    && /^merge origin\/main \([0-9a-f]{12}\) into change\/prove$/.test(git(CANONICAL, 'log', '-1', '--format=%s', 'change/prove').trim()), provedOut);
  // AMENDMENT 2 (01/12 18:41Z): the merge reaches main, so it is authored and committed as the repository's own
  // identity - the one the lander's commits have - never an invented one.
  check('...and the merge commit carries the repository identity, author and committer (amendment 2)',
    git(CANONICAL, 'log', '-1', '--format=%an|%ae|%cn|%ce', 'change/prove').trim()
      === 'Magaav|73175452+Magaav@users.noreply.github.com|Magaav|73175452+Magaav@users.noreply.github.com',
    git(CANONICAL, 'log', '-1', '--format=%an|%ae|%cn|%ce %s', 'change/prove').trim());
  check('...runs the ship check for its plan in the WORKER tree, at low priority (job 1b)',
    /plan narrow 1 row\(s\), running bash scripts\/ship-check.sh in .*worker-tree-prove at low priority/.test(provedOut)
    && runsOf(runs).length === 1 && fs.realpathSync(runsOf(runs)[0]) === fs.realpathSync(TREE), provedOut + JSON.stringify(runsOf(runs)));
  check('...in a base tree of its own, so no other proof slot can hold its red-row re-run (amendment 16:00Z)',
    runsOf(bases).length === 1 && runsOf(bases)[0] === 'ship-base-work-1', JSON.stringify(runsOf(bases)));
  check('...and records the proof for the merged tree (job 1d: the tree sha, written by the run)',
    /green in \d+s on origin\/main [0-9a-f]{12} \+ the branch/.test(provedOut)
    && qJson(['history', '--limit', '40']).some(e => { try { const f = JSON.parse(e.detail); return e.action === 'worker-proven' && f.branch === 'change/prove' && f.merged && f.base && f.digest; } catch { return false; } }), provedOut);
  const landed = q(['land', '--branch', 'change/prove', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs, STUB_SHIP_PLANS: plans}});
  const landedOut = landed.stdout + landed.stderr;
  const landedId = rowIdOf(landedOut);
  const phases = qJson(['history', '--limit', '40']).filter(e => e.action === 'phases' && e.queue_id === landedId).map(e => { try { return JSON.parse(e.detail); } catch { return {}; } });
  check('a landing on a worker-proven branch holds the lease for the merge and the push only (job 2)',
    landed.status === 0 && /the worker proved [0-9a-f]{12} in its own tree/.test(landedOut) && /merges and pushes only/.test(landedOut)
    && !/retest required/.test(landedOut) && runsOf(runs).length === 1, landedOut);
  check('...and its phases row spends nothing on checks', phases.length > 0 && phases.every(p => !Number(p.checks)), JSON.stringify(phases));
  check('...and an already proven merge does not plan again in the shared static tree',
    runsOf(plans).length === 1 && fs.realpathSync(runsOf(plans)[0]) === fs.realpathSync(TREE), JSON.stringify(runsOf(plans)));

  // (1e) DERIVED FILES FOLLOW THE MERGE (factory-root 15/12): 8 proofs that day went red on a generated file
  // (lua/core/refusal_codes.lua, the module map) that was right on each side and stale only on the merged tree. The
  // prove merge runs scripts/regenerate.sh and puts what it wrote into the merge commit.
  {
    const REGEN = [
      '#!/usr/bin/env bash',
      'mkdir -p gen; ls docs | sort > gen/derived.txt',
      "if git status --porcelain -uall -- gen | grep -q .; then echo 'regenerate: changed gen/derived.txt'; echo 'regenerate: changed_count 1'; else echo 'regenerate: changed_count 0'; fi",
      ''].join('\n');
    // main already carries the stub ship check (an earlier case landed it); the branch adds only its generator.
    branch('change/prove-regen', 'scripts/regenerate.sh', REGEN);
    const RTREE = path.join(WORK, 'worker-tree-prove-regen');
    git(CANONICAL, 'worktree', 'add', '-q', RTREE, 'change/prove-regen');
    moveMain('docs/prove-regen-main.md', '# main moves under a branch with a generator\n', 'fixture: main moves before the regen proof');
    const rp = prove('change/prove-regen', RTREE, {STUB_SHIP_RUNS: path.join(WORK, 'prove-regen-runs')});
    const rpOut = rp.stdout + rp.stderr;
    const files = git(CANONICAL, 'show', '--name-only', '--format=%s', 'change/prove-regen').trim().split('\n');
    check('prove regenerates derived files on the merged tree and puts them in the merge commit (factory-root 15/12)',
      rp.status === 0 && /regenerated after the merge: gen\/derived\.txt \(in the merge commit\)/.test(rpOut)
      && /^merge origin\/main/.test(files[0]) && files.includes('gen/derived.txt')
      && git(CANONICAL, 'show', 'change/prove-regen:gen/derived.txt').includes('prove-regen-main.md'), rpOut + '\n' + files.join(' '));
    // ...AND WITHOUT A MERGE (law 22, 15/12): a branch that already contains main - its worker merged it by hand, or
    // its own change made the derived file stale (the item-29 codes, 5fbd70d1b; bash-fails-loudly, 03759fa20) - had
    // no merge here, so regenerate never ran and test-refusal-contract went red after a full proof. Every proof
    // regenerates; with no merge commit to amend, what it wrote is one commit of its own on the branch.
    branch('change/prove-regen-own', 'scripts/regenerate.sh', REGEN);
    const OTREE = path.join(WORK, 'worker-tree-prove-regen-own');
    git(CANONICAL, 'worktree', 'add', '-q', OTREE, 'change/prove-regen-own');
    const op = prove('change/prove-regen-own', OTREE, {STUB_SHIP_RUNS: path.join(WORK, 'prove-regen-own-runs')});
    const opOut = op.stdout + op.stderr;
    const ownFiles = git(CANONICAL, 'show', '--name-only', '--format=%s', 'change/prove-regen-own').trim().split('\n');
    check('prove regenerates derived files when no merge was needed, in a commit of its own (law 22, 15/12)',
      op.status === 0 && /regenerated: gen\/derived\.txt \(in a commit of its own\)/.test(opOut)
      && /^regenerate derived files: gen\/derived\.txt/.test(ownFiles[0]) && ownFiles.includes('gen/derived.txt')
      && git(OTREE, 'status', '--porcelain').trim() === '', opOut + '\n' + ownFiles.join(' '));
  }
  // EVERY AUTOMATED MERGE IGNORES rerere (factory-root 15/12): rerere.enabled is on in the operator's own git config,
  // and twice that day a merge the queue made replayed an old, wrong resolution with no conflict shown.
  {
    const src = fs.readFileSync(path.join(path.dirname(CLI), 'landing-queue.mjs'), 'utf8');
    const merges = src.split('\n').filter(l => /'merge', '(--no-ff|-q)'/.test(l));
    check('every merge landing-queue makes passes -c rerere.enabled=false',
      merges.length >= 6 && merges.every(l => l.includes("'rerere.enabled=false', ...MERGE_DRIVERS, 'merge'")), merges.filter(l => !l.includes('rerere.enabled=false')).join('\n'));
    // ...and every one merges the module map by id (scripts/lib/module-map-merge.mjs): a text merge of that file is
    // what refused #612 after a full proof.
    check('every merge landing-queue makes turns on the module-map merge driver',
      merges.every(l => l.includes('...MERGE_DRIVERS')), merges.filter(l => !l.includes('MERGE_DRIVERS')).join('\n'));
  }

  // (4) A COMMIT AFTER THE PROOF VOIDS IT. The branch tip is another tree, so the proof does not cover what would be
  // pushed; the door proves it again, off the lease, and the landing is still a merge and a push.
  branch('change/prove-moved', 'docs/prove-moved.md', '# moves\n');
  const runs2 = path.join(WORK, 'prove-runs-2');
  const TREE2 = path.join(WORK, 'worker-tree-moved');
  git(CANONICAL, 'worktree', 'add', '-q', TREE2, 'change/prove-moved');
  const bases2 = path.join(WORK, 'prove-bases-2');
  check('(the fixture proves a second branch)', prove('change/prove-moved', TREE2, {STUB_SHIP_RUNS: runs2, STUB_SHIP_BASES: bases2}).status === 0);
  fs.writeFileSync(path.join(TREE2, 'lua/core/prove-moved.lua'), 'return 3\n');
  git(TREE2, 'add', '-A');
  git(TREE2, 'commit', '-q', '-m', 'change/prove-moved: a commit after the proof');
  const movedLand = q(['land', '--branch', 'change/prove-moved', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs2, STUB_SHIP_BASES: bases2}});
  const movedOut = movedLand.stdout + movedLand.stderr;
  check('a commit after the proof voids it - and the branch still lands',
    movedLand.status === 0 && /the worker's proof is for [0-9a-f]{12} and the branch has moved since - a commit after a proof voids it/.test(movedOut), movedOut);
  check('...the tree that lands is proven OFF the lease, not on it',
    runsOf(runs2).length === 2 && /door-proof-tree$/.test(runsOf(runs2)[1]) && !runsOf(runs2).some(dir => fs.realpathSync(dir) === fs.realpathSync(CANONICAL)), JSON.stringify(runsOf(runs2)) + movedOut);
  check('...and the door re-proves it in a base tree of its own (amendment 16:00Z)', JSON.stringify(runsOf(bases2)) === JSON.stringify(['ship-base-work-1', 'ship-base-door-1']), JSON.stringify(runsOf(bases2)));

  // (3) MAIN MOVES UNDER A PROOF: only what moved is proven again, in a proof tree, and the landing is still a merge.
  branch('change/prove-upstream', 'docs/prove-upstream.md', '# upstream\n');
  const runs3 = path.join(WORK, 'prove-runs-3');
  const TREE3 = path.join(WORK, 'worker-tree-upstream');
  git(CANONICAL, 'worktree', 'add', '-q', TREE3, 'change/prove-upstream');
  check('(the fixture proves a third branch)', prove('change/prove-upstream', TREE3, {STUB_SHIP_RUNS: runs3}).status === 0);
  const provenTree = git(CANONICAL, 'rev-parse', 'change/prove-upstream').trim();
  moveMain('lua/core/prove-upstream-main.lua', 'return 4\n', 'fixture: main moves after the proof');
  const plans3 = path.join(WORK, 'door-plans-3');
  const upLand = q(['land', '--branch', 'change/prove-upstream', '--owner', SESSION], {env: {STUB_SHIP_RUNS: runs3, STUB_SHIP_PLANS: plans3}});
  const upOut = upLand.stdout + upLand.stderr;
  check('main moving under a proof re-proves it, in a proof tree, for what moved (job 3)',
    upLand.status === 0 && /was proven, and main moved since/.test(upOut)
    && new RegExp('the diff is from ' + provenTree.slice(0, 12) + ', where it was last proven').test(upOut)
    && runsOf(runs3).length === 2 && /door-proof-tree$/.test(runsOf(runs3)[1]), upOut + JSON.stringify(runsOf(runs3)));
  check('...a changed input on main forces a fresh plan despite a green for this exact branch tip',
    runsOf(plans3).length === 1 && path.basename(runsOf(plans3)[0]) === 'static-tree', JSON.stringify(runsOf(plans3)));
  check('...and that landing spends the lease on the merge and the push only', !/retest required/.test(upOut), upOut);

  // (amendment 01/12 16:00Z) The off-lease line's red-row re-run is in the SLOT's base tree: measured 16:00Z, an
  // off-lease ship-check waited 40+ min on the one ship-base-background lock another slot's confirmation held.
  // A TEST-RELEVANT change: a docs-only branch's tree digest is main's own, which the earlier rows have already
  // proven (a docs move cannot change a check), so the off-lease line would rightly skip it.
  branch('change/prove-full', 'lua/core/prove-full.lua', 'return 5\n');
  const runs4 = path.join(WORK, 'prove-runs-4');
  const bases4 = path.join(WORK, 'prove-bases-4');
  const full = q(['land', '--branch', 'change/prove-full', '--owner', SESSION], {env: {STUB_PLAN: 'full', STUB_SHIP_RUNS: runs4, STUB_SHIP_BASES: bases4}});
  check('an off-lease proof takes the base tree of its own slot',
    full.status === 0 && runsOf(bases4).length === 1 && /^ship-base-offlease-[12]$/.test(runsOf(bases4)[0]) && /offlease-tree/.test(runsOf(runs4)[0] || ''),
    full.stdout + full.stderr + JSON.stringify(runsOf(bases4)) + JSON.stringify(runsOf(runs4)));

  // (1c) RED ROWS COME BACK TO THE SAME WORKER, BOUNDED: three rounds, then the status line says needs a human.
  branch('change/prove-red', 'docs/prove-red.md', '# red\n');
  const TREE4 = path.join(WORK, 'worker-tree-red');
  git(CANONICAL, 'worktree', 'add', '-q', TREE4, 'change/prove-red');
  const reds = [];
  for (let round = 1; round <= 3; round++) reds.push(prove('change/prove-red', TREE4,
    {STUB_PROVE_RED: '1', WA_FACTORY_EVENT_BIN: round === 3 ? 'false' : sink}));
  const failures = proofEvents().filter(args => eventArg(args,'step') === 'proof.red');
  check('separate red attempts publish different identities', failures.length === 2
    && new Set(failures.map(args => JSON.parse(eventArg(args,'proof')).attempt)).size === 2, JSON.stringify(failures));
  check('a failed notification does not change a red verdict', reds[2].status === 1 && /proof notification failed/.test(reds[2].stderr), reds[2].stderr);
  const redOut = reds.map(r => r.stdout + r.stderr).join('\n---\n');
  check('a red prove hands the failing rows back, with its round',
    reds.every(r => r.status === 1) && /RED in \d+s \(round 1 of 3\) - fix the rows below/.test(redOut) && /red: scripts\/test-prove-red\.lua/.test(redOut), redOut);
  check('...the third round says NEEDS A HUMAN', /round 3 of 3\) - NEEDS A HUMAN/.test(redOut), redOut);
  const redStatus = q(['status']).stdout;
  check('...and the status line counts the rounds and the branch that needs a human',
    /worker proofs \(24 h\): \d+ proven, \d+ red round\(s\), rounds 3 per branch; needs a human: 1 \(change\/prove-red\) - RED/.test(redStatus), redStatus);
  check('(the fixture proves it green after the rounds)', prove('change/prove-red', TREE4).status === 0);
  const greenStatus = q(['status']).stdout;
  check('...and a green proof takes the branch off the needs-a-human line', /needs a human: 0/.test(greenStatus), greenStatus);

  // WHO PROVED, WHO APPROVED, WHO ACTED (session-control C, Victor 16/12: "just informative"). Measured 16/12: session
  // 19fbb350 approved and landed (#638) a proof session 7b270076 had started, and 7b270076 learned it only from a
  // transcript. The queue's log names every prover; a door's act is one row more; the starter is told once per act by
  // another session, best-effort; and a session's rounds are its own, so another session's prove after "NEEDS A HUMAN"
  // is the fresh review the label asked for. The note binary is a stub that writes its argv, one call per line.
  {
    const t0 = Math.floor(Date.now() / 1000);
    const ledger = new DatabaseSync(LEDGER);
    ledger.prepare('INSERT OR REPLACE INTO sessions VALUES(?,?,?,?)').run(OTHER, t0 - 60, null, t0);
    ledger.close();
    const NOTES = path.join(WORK, 'who-notes');
    const NOTE_BIN = path.join(WORK, 'wa-note-stub');
    fs.writeFileSync(NOTE_BIN, '#!/usr/bin/env bash\n(IFS="|"; printf "%s\\n" "$*") >> ' + JSON.stringify(NOTES) + '\nexit "${STUB_NOTE_EXIT:-0}"\n');
    fs.chmodSync(NOTE_BIN, 0o755);
    const notes = () => runsOf(NOTES);
    const noteOf = (to, text, by) => ['session', 'note', to, text, '--by', by, '--label', 'Factory'].join('|');
    const proveAs = (owner, name, tree, env = {}) => spawnSync(process.execPath, [CLI, 'prove', '--branch', name, '--worktree', tree, '--owner', owner, '--repo', CANONICAL],
      {encoding: 'utf8', env: {...ENV, WA_FACTORY_NOTE_BIN: NOTE_BIN, ...env}, timeout: 180000});
    const act = (args, env = {}) => q(['act', ...args], {env: {WA_FACTORY_NOTE_BIN: NOTE_BIN, ...env}});
    const S1 = SESSION.slice(0, 8), S2 = OTHER.slice(0, 8);
    // `landing-queue: ` is the prefix of every line the queue says.
    const whoRe = (started, approved, last, verb) => new RegExp('^(landing-queue: )?proof started by ' + started + ' \u00b7 approved by ' + approved
      + ' \u00b7 last ' + last + ' ' + verb + ' \\d+ s ago$', 'm');

    branch('change/who', 'docs/who.md', '# who\n');
    const WTREE = path.join(WORK, 'worker-tree-who');
    git(CANONICAL, 'worktree', 'add', '-q', WTREE, 'change/who');
    check('(the fixture proves change/who as the first session)', proveAs(SESSION, 'change/who', WTREE).status === 0);
    const who1 = q(['who', '--branch', 'change/who']);
    check('who prints ONE line per branch: who started its proof, who approved it, and the last act with its age',
      who1.status === 0 && who1.stdout.trim().split('\n').length === 1 && whoRe(S1, '-', S1, 'proved \\(green\\)').test(who1.stdout.trim()), who1.stdout + who1.stderr);
    const own = act(['--branch', 'change/who', '--action', 'approved', '--by', SESSION, '--id', '41']);
    check('an act by the session that started the proof is recorded and tells nobody',
      own.status === 0 && notes().length === 0 && whoRe(S1, S1, S1, 'approved').test(own.stdout), own.stdout + own.stderr);
    const other = act(['--branch', 'change/who', '--action', 'approved', '--by', OTHER, '--id', '42']);
    check('an approval by ANOTHER session makes exactly one note call, to the starter, naming the actor, the branch and the request',
      other.status === 0 && notes().length === 1 && notes()[0] === noteOf(SESSION, OTHER + ' approved change/who (#42)', OTHER), other.stdout + other.stderr + JSON.stringify(notes()));
    check('...and the who line says who approved it and who acted last, and the answer names the note',
      whoRe(S1, S2, S2, 'approved').test(other.stdout)
      && /note to 11111111: 22222222-3333-4444-5555-666666666666 approved change\/who \(#42\)/.test(other.stdout), other.stdout);
    const failed = act(['--branch', 'change/who', '--action', 'queued', '--by', OTHER, '--id', '43'], {STUB_NOTE_EXIT: '3'});
    check('a note that cannot be posted never fails the step: exit 0, the act recorded, and the answer says it was not posted',
      failed.status === 0 && notes().length === 2 && /note to 11111111 NOT posted \(exit 3\): best-effort, nothing else changed/.test(failed.stdout)
      && whoRe(S1, S2, S2, 'queued').test(failed.stdout), failed.stdout + failed.stderr);
    const listed = qJson(['status']).who || [];
    const entry = listed.find(w => w.branch === 'change/who');
    check('status --json carries the same who for the branch',
      Boolean(entry) && entry.started_by === SESSION && entry.approved_by === OTHER && entry.last.verb === 'queued' && entry.line.startsWith('proof started by ' + S1), JSON.stringify(listed));

    branch('change/who-red', 'docs/who-red.md', '# who red\n');
    const RTREE = path.join(WORK, 'worker-tree-who-red');
    git(CANONICAL, 'worktree', 'add', '-q', RTREE, 'change/who-red');
    const spent = [];
    for (let round = 1; round <= 3; round++) spent.push(proveAs(SESSION, 'change/who-red', RTREE, {STUB_PROVE_RED: '1'}));
    const spentOut = spent.map(r => r.stdout + r.stderr).join('\n---\n');
    check('the round that spends a session\'s rounds names whose they were: another session or a human may prove it again',
      spent.every(r => r.status === 1) && /\(round 3 of 3\) - NEEDS A HUMAN: this branch has spent its rounds; rounds spent by 11111111: another session or a human may prove it again/.test(spentOut), spentOut);
    const before = notes().length;
    const freshRuns = path.join(WORK, 'who-red-runs');
    const fresh = proveAs(OTHER, 'change/who-red', RTREE, {STUB_PROVE_RED: '1', STUB_SHIP_RUNS: freshRuns});
    const freshOut = fresh.stdout + fresh.stderr;
    check('another session\'s prove after the rounds are spent runs, as its own round 1 - the fresh review, not NEEDS A HUMAN',
      fresh.status === 1 && runsOf(freshRuns).length === 1 && !/NEEDS A HUMAN/.test(freshOut)
      && /RED in \d+s \(round 1 of 3\) - fix the rows below and prove again \(a fresh review: 3 round\(s\) before it were spent by 11111111\)/.test(freshOut), freshOut);
    check('...and that re-prove tells the starter of the proof it replaced, once',
      notes().length === before + 1 && notes()[before] === noteOf(SESSION, OTHER + ' re-proved change/who-red', OTHER) && /note to 11111111: /.test(freshOut), freshOut + JSON.stringify(notes()));
    const again = proveAs(SESSION, 'change/who-red', RTREE, {STUB_PROVE_RED: '1'});
    const againOut = again.stdout + again.stderr;
    check('the session that spent the rounds, asking again, keeps today\'s answer: NEEDS A HUMAN',
      again.status === 1 && /\(round 4 of 3\) - NEEDS A HUMAN: this branch has spent its rounds; rounds spent by 11111111, 22222222: another session or a human may prove it again/.test(againOut), againOut);
  }

  // (1a, conflict) A CONFLICT GOES BACK TO THE SAME WORKER, NAMED, AND NOTHING IS PROVEN.
  branch('change/prove-conflict', 'docs/a.md', '# branch side\n');
  const TREE5 = path.join(WORK, 'worker-tree-conflict');
  git(CANONICAL, 'worktree', 'add', '-q', TREE5, 'change/prove-conflict');
  const conflictTip = git(CANONICAL, 'rev-parse', 'change/prove-conflict').trim();
  moveMain('docs/a.md', '# main side\n', 'fixture: a conflicting main move');
  const conflicted = prove('change/prove-conflict', TREE5);
  const conflictOut = conflicted.stdout + conflicted.stderr;
  check('a conflict comes back to the same worker with its paths, and nothing is proven',
    conflicted.status === 75 && /prove_conflict: origin\/main [0-9a-f]{12} does not merge into change\/prove-conflict \(round 1 of 3\)/.test(conflictOut)
    && /docs\/a\.md/.test(conflictOut) && git(CANONICAL, 'rev-parse', 'change/prove-conflict').trim() === conflictTip
    && git(TREE5, 'status', '--porcelain').trim() === ''
    && !qJson(['history', '--limit', '40']).some(e => { try { return e.action === 'worker-proven' && JSON.parse(e.detail).branch === 'change/prove-conflict'; } catch { return false; } }), conflictOut);

  // A TREE WITH NO SHIP CHECK HAS NO PLAN TO RUN: refused by name, before anything is merged into the branch.
  branch('change/prove-noship', 'docs/prove-noship.md', '# no ship check\n');
  git(CANONICAL, 'checkout', '-q', 'change/prove-noship');
  try { git(CANONICAL, 'rm', '-q', 'scripts/ship-check.sh'); } catch {}
  git(CANONICAL, 'commit', '-q', '-m', 'change/prove-noship: no ship check in this tree');
  git(CANONICAL, 'checkout', '-q', 'main');
  const TREE6 = path.join(WORK, 'worker-tree-noship');
  git(CANONICAL, 'worktree', 'add', '-q', TREE6, 'change/prove-noship');
  const noShipTip = git(CANONICAL, 'rev-parse', 'change/prove-noship').trim();
  const noShip = prove('change/prove-noship', TREE6);
  check('a tree with no ship check is refused by name, before anything is merged',
    noShip.status === 75 && /prove_no_ship_check/.test(noShip.stdout + noShip.stderr) && git(CANONICAL, 'rev-parse', 'change/prove-noship').trim() === noShipTip,
    noShip.stdout + noShip.stderr);

  // NO IDENTITY, NO MERGE (amendment 2): a repository with no configured identity refuses the proof, before any
  // merge is made. Both configs are blanked for the length of one call, and restored at once.
  branch('change/prove-noid', 'docs/prove-noid.md', '# no identity\n');
  const TREE7 = path.join(WORK, 'worker-tree-noid');
  git(CANONICAL, 'worktree', 'add', '-q', TREE7, 'change/prove-noid');
  const noIdTip = git(CANONICAL, 'rev-parse', 'change/prove-noid').trim();
  const blankHome = path.join(WORK, 'home-no-identity');
  fs.mkdirSync(blankHome, {recursive: true});
  let noId;
  try {
    git(CANONICAL, 'config', '--unset', 'user.name');
    git(CANONICAL, 'config', '--unset', 'user.email');
    noId = prove('change/prove-noid', TREE7, {HOME: blankHome, GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_SYSTEM: '/dev/null'});
  } finally {
    try { git(CANONICAL, 'config', 'user.name', 'Magaav'); } catch {}
    try { git(CANONICAL, 'config', 'user.email', '73175452+Magaav@users.noreply.github.com'); } catch {}
  }
  check('a repository with no identity is refused by name, and nothing is merged',
    noId.status === 75 && /prove_no_identity: .*has no identity configured/.test(noId.stdout + noId.stderr)
      && git(CANONICAL, 'rev-parse', 'change/prove-noid').trim() === noIdTip,
    noId.stdout + noId.stderr);


  // A BOUND ON CONCURRENT PROVES (amendment 2): WA_PROVE_SLOTS at a time, a slot for each, its own base tree each,
  // and a third prove that waits and says whose work it is waiting for. The stub holds until the test lets go.
  {
    const HOLD_STUB = '#!/usr/bin/env bash\nif [ "${1:-}" = --plan ]; then echo "plan narrow 1 row(s)"; exit 0; fi\necho "$PWD" >> "${STUB_SHIP_RUNS:-/dev/null}"\necho "${WA_SHIP_BASE_NAME:-}" >> "${STUB_SHIP_BASES:-/dev/null}"\ni=0; while [ ! -e "${STUB_PROVE_HOLD:-/nonexistent}" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done\necho "stub ship-check green"; exit 0\n';
    const hold = path.join(WORK, 'prove-slot-hold');
    const slotRuns = path.join(WORK, 'prove-slot-runs');
    const slotBases = path.join(WORK, 'prove-slot-bases');
    const slotEnv = {WA_PROVE_SLOTS: '2', STUB_PROVE_HOLD: hold, STUB_SHIP_RUNS: slotRuns, STUB_SHIP_BASES: slotBases};
    const trees = [];
    for (const n of ['1', '2', '3']) {
      branch('change/slot-' + n, 'scripts/ship-check.sh', HOLD_STUB);
      const tree = path.join(WORK, 'worker-tree-slot-' + n);
      git(CANONICAL, 'worktree', 'add', '-q', tree, 'change/slot-' + n);
      trees.push(tree);
    }
    const proves = ['1', '2', '3'].map((n, i) => lander(['prove', '--branch', 'change/slot-' + n, '--worktree', trees[i], '--owner', SESSION], slotEnv));
    // Which of the three waits is a race, not a fact: wait for ANY of them to say it, so the row measures the
    // bound and the line, not the scheduler.
    let waited = '';
    for (let i = 0; i < 600 && !waited; i++) {
      const said = proves.find(p => /waiting for a prove slot/.test(p.out));
      if (said) waited = said.out; else await new Promise(r => setTimeout(r, 100));
    }
    check('a third prove waits for a slot, one line, naming the two it waits for',
      /waiting for a prove slot \(2 at a time\): change\/slot-\d \(pid \d+, \d+ s\), change\/slot-\d \(pid \d+, \d+ s\)/.test(waited), waited);
    for (let i = 0; i < 120 && runsOf(slotRuns).length < 2; i++) await new Promise(r => setTimeout(r, 100));
    check('...and only two ship checks run while both slots are taken', runsOf(slotRuns).length === 2, JSON.stringify(runsOf(slotRuns)));
    fs.writeFileSync(hold, 'go');
    for (const p of proves) await p.ended;
    const slotNames = runsOf(slotBases);
    check('...then all three run, each in the base tree of its slot',
      proves.every(p => p.code === 0) && runsOf(slotRuns).length === 3
        && slotNames.length === 3 && new Set(slotNames).size === 2 && slotNames.every(n => /^ship-base-work-[12]$/.test(n)),
      proves.map(p => p.code).join(',') + ' ' + JSON.stringify(slotNames) + proves.map(p => p.out).join('\n'));

    // ONE PROOF PER BRANCH (factory-unjam, 15/12): two sessions proved change/land-free together, each in a slot, for
    // one answer. A second prove of a branch whose prove is alive is refused by name, and the first one still ends.
    const dupHold = path.join(WORK, 'prove-dup-hold');
    const dupRuns = path.join(WORK, 'prove-dup-runs');
    branch('change/dup', 'scripts/ship-check.sh', HOLD_STUB);
    const dupTree = path.join(WORK, 'worker-tree-dup');
    git(CANONICAL, 'worktree', 'add', '-q', dupTree, 'change/dup');
    const dupEnv = {STUB_PROVE_HOLD: dupHold, STUB_SHIP_RUNS: dupRuns};
    const first = lander(['prove', '--branch', 'change/dup', '--worktree', dupTree, '--owner', SESSION], dupEnv);
    for (let i = 0; i < 200 && runsOf(dupRuns).length < 1; i++) await new Promise(r => setTimeout(r, 100));
    const second = prove('change/dup', dupTree, dupEnv);
    check('a second prove of a branch being proven is refused by name, naming the first',
      second.status === 75 && /prove_running: change\/dup is already being proven by pid \d+/.test(second.stdout + second.stderr), second.stdout + second.stderr);
    fs.writeFileSync(dupHold, 'go');
    await first.ended;
    check('...and the first prove still ends green, the only ship check that ran', first.code === 0 && runsOf(dupRuns).length === 1, first.out + JSON.stringify(runsOf(dupRuns)));
    const after = prove('change/dup', dupTree, {STUB_PROVE_HOLD: dupHold, STUB_SHIP_RUNS: dupRuns});
    check('...and once it has ended the branch can be proven again', after.status === 0, after.stdout + after.stderr);
  }

  // A PROOF IS JUDGED OUTSIDE ANY wa PROCESS TREE (factory-unjam 15/12): a prove started from a wa turn ran its ship
  // check under `wa serve` with WASM_AGENT_IN_TURN=1, and the update rows refused there while main-health had them
  // green. Under a wa ancestor (the WA_PROVE_UNDER_WA seam) the stub must see no turn marker and no prove above it.
  {
    const TRACE_STUB = '#!/usr/bin/env bash\nif [ "${1:-}" = --plan ]; then echo "plan narrow 1 row(s)"; exit 0; fi\n{ echo "turn=${WASM_AGENT_IN_TURN:-unset} session=${WASM_AGENT_SESSION_ID:-unset}"; p=$PPID; while [ "$p" -gt 1 ] 2>/dev/null; do echo "up: $(tr \'\\0\' \' \' < /proc/$p/cmdline 2>/dev/null)"; p=$(awk \'/^PPid:/{print $2}\' /proc/$p/status 2>/dev/null); done; } >> "${STUB_TRACE:-/dev/null}"\necho "stub ship-check green"; exit 0\n';
    branch('change/under-wa', 'scripts/ship-check.sh', TRACE_STUB);
    const tree = path.join(WORK, 'worker-tree-under-wa');
    git(CANONICAL, 'worktree', 'add', '-q', tree, 'change/under-wa');
    const trace = path.join(WORK, 'under-wa-trace');
    const ran = prove('change/under-wa', tree, {WA_PROVE_UNDER_WA: '1', WASM_AGENT_IN_TURN: '1', WASM_AGENT_SESSION_ID: SESSION, STUB_TRACE: trace});
    const said = ran.stdout + ran.stderr;
    const seen = fs.existsSync(trace) ? fs.readFileSync(trace, 'utf8') : '';
    check('a prove under a wa ancestor is green and says where its ship check ran', ran.status === 0 && /this run is under wa/.test(said), said);
    check('...and the ship check saw no turn or session marker', /turn=unset session=unset/.test(seen), seen);
    if (/runs outside it \(systemd-run --user\)/.test(said)) {
      check('...and no prove process above it: it ran outside the tree that started it', !/landing-queue\.mjs prove/.test(seen), seen);
    } else {
      console.log('note: systemd-run --user is not available to this row, so only the markers were judged: ' + said.split('\n').find(l => /systemd-run/.test(l)));
    }
  }

  // A DIRTY TREE HAS NO SHA TO PROVE: the proof names the tree, so uncommitted work is refused by name.
  fs.writeFileSync(path.join(TREE, 'docs/prove-dirty.md'), '# uncommitted\n');
  const dirty = prove('change/prove', TREE);
  check('prove refuses a dirty tree by name: a proof names the tree it ran on',
    dirty.status === 75 && /prove_dirty: .*uncommitted change\(s\): \?\? docs\/prove-dirty\.md/.test(dirty.stdout + dirty.stderr), dirty.stdout + dirty.stderr);
}

await fx.run(async () => {
  fixture();
  await proveLane();
});
