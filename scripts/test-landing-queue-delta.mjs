#!/usr/bin/env node
// The upstream delta and the proof: what a landing retests when main moved under it (a docs-only move skips the
// branch suite, a Lua move forces it), the preflight that proves a branch without the lease, and the drift guards
// over the compiled-inputs classifier and the list of documents a check reads.
//
// Row: `check landing-queue-delta node scripts/test-landing-queue-delta.mjs` (scripts/fast.sh). Every part builds its own fixture
// repository, ledger and home (scripts/lib/landing-queue-fixture.mjs), so the parts run in parallel and share nothing.
import fs from 'node:fs';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {DatabaseSync} from 'node:sqlite';
import {compiledInput, treeDigest, CHECK_INPUTS, testRelevant} from './lib/landing-queue.mjs';
import {createQueueFixture, detachUnderWaCli} from './lib/landing-queue-fixture.mjs';

await detachUnderWaCli(import.meta.url);
const fx = createQueueFixture({part: 'delta'});
const {REPO, WORK, ORIGIN, CANONICAL, SESSION, check, git, q, qJson, rowIdOf, lander, waitFor, release, fixture, branch, upstreamMove} = fx;

// ---- 3. the upstream delta decides what is retested ---------------------------------------------
async function deltaClassification() {
  branch('change/proven', 'lua/core/z.lua', 'return 7\n');
  const record = q(['record', '--tree', 'change/proven', '--owner', SESSION, '--command', 'fixture focused checks']);
  check('a producer can record what its checks proved, keyed by the tree', record.status === 0, record.stderr);
  const proof = JSON.parse(q(['record', '--tree', 'change/proven', '--owner', SESSION, '--json']).stdout);
  check('the proof is a digest over the tree\'s test inputs', /^[0-9a-f]{64}$/.test(proof.digest) && proof.inputs > 0, JSON.stringify(proof));

  // Hold the lease so the branch has to WAIT while main moves: the measured situation.
  const holder = lander(['acquire', '--branch', 'change/holder', '--owner', SESSION, '--wait-seconds', '60']);
  const holderId = rowIdOf(await waitFor(holder, /GRANTED/, 'the fixture holder'));
  const landerProcess = lander(['land', '--branch', 'change/proven', '--owner', SESSION, '--dry-run']);
  await waitFor(landerProcess, /waiting: position 1 of 2/, 'the branch to queue behind the holder');

  upstreamMove('docs/extra.md', '# extra\n', 'docs: an extra page');
  release(holderId);
  const skipped = await waitFor(landerProcess, /(retest skipped|RETEST REQUIRED)/, 'the delta to be classified');
  check('a docs-only upstream move is classified as docs-only', /docs-only: \d+ path\(s\) moved, none of them read by a check/.test(skipped), skipped);
  check('a docs-only upstream move skips the branch suite', /retest skipped/.test(skipped) && !/RETEST REQUIRED/.test(skipped), skipped);
  check('the skip is by digest identity, and it says so',
    /already proven by 11111111-2222-3333-4444-555555555555/.test(skipped), skipped);
  await landerProcess.ended;
  check('the lander exits 0 for a skipped retest (dry run)', landerProcess.code === 0, String(landerProcess.code));

  // The same queue, the same branch, a Lua move instead: the lander is queued first, so the delta it
  // meets is the one that names the changed input.
  const forcedHolder = lander(['acquire', '--branch', 'change/holder-two', '--owner', SESSION, '--wait-seconds', '60']);
  const forcedHolderId = rowIdOf(await waitFor(forcedHolder, /GRANTED/, 'the second fixture holder'));
  // Since the ship rule (five-lanes step 1, 30/11) a landing always has its check command - the ship check - so
  // a required retest RUNS instead of being refused retest_required. The dry run shows the decision and the
  // input that forced it without running anything.
  const forcedLander = lander(['land', '--branch', 'change/proven', '--owner', SESSION, '--dry-run']);
  await waitFor(forcedLander, /waiting: position 1 of 2/, 'the branch to queue behind the second holder');
  upstreamMove('lua/core/w.lua', 'return 4\n', 'lua: add w');
  release(forcedHolderId);
  const forced = await waitFor(forcedLander, /would merge .* after a retest/, 'the Lua move to force a retest');
  await forcedLander.ended;
  check('a Lua move of upstream forces a retest', /after a retest/.test(forced), forced);
  check('and the decision lists the changed input', /lua\/core\/w\.lua/.test(forced), forced);
  check('the forced retest says which class moved', /can change a check result \(lua\)/.test(forced), forced);

  // With the checks supplied the same landing runs them on the merged tree and publishes.
  const landed = q(['land', '--branch', 'change/proven', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a forced retest lands once its checks pass', landed.status === 0, landed.stdout + landed.stderr);
  check('the forced retest ran the checks on the merged tree', /checks passed/.test(landed.stdout) && /fixture-checks-ran/.test(landed.stdout), landed.stdout);
  const originMain = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  const canonicalHead = git(CANONICAL, 'rev-parse', 'HEAD').trim();
  check('the landing is on origin/main and read back', originMain === canonicalHead && /readback origin refs\/heads\/main/.test(landed.stdout), landed.stdout);
  // A SHIP PUBLISHES NOTHING (moved by "a ship publishes nothing", Fable 30/11): the per-landing publish this row
  // used to assert - both targets in one run, from a pinned worktree, beside the train - left the ship path, because
  // the ship environment runs branch code and must hold no signing access. The release lane's
  // scripts/factory-artifact.sh builds the newest health-green commit instead (scripts/test-factory-artifact.sh).
  check('a ship never calls the publisher', !fs.existsSync(path.join(WORK, 'publisher-args')), 'publisher-args exists');
  check('and its output names no release', !/release (covered|failed|published)/.test(landed.stdout), landed.stdout);
  const landedRow = qJson(['history', '--limit', '50']).find(row => row.action === 'landed' && /change\/proven/.test(row.detail || ''));
  check('the landing row is finished with no release in it', Boolean(landedRow), JSON.stringify(landedRow));
  const phasesRow = qJson(['history', '--limit', '50']).find(row => row.action === 'phases');
  check('every outcome logs where its seconds went (a phases row)', phasesRow && /"checks":\d+/.test(phasesRow.detail), JSON.stringify(phasesRow));

  const after = q(['classify', '--from', 'HEAD~1', '--to', 'HEAD', '--json']);
  const delta = JSON.parse(after.stdout);
  check('classify reports the moved paths with their classes',
    delta.paths.length > 0 && delta.paths.every(entry => typeof entry.class === 'string'), JSON.stringify(delta.paths));
  check('classify says a code move is test-relevant', delta.retest.required === true, JSON.stringify(delta.retest));

  // A publisher that would fail cannot touch a ship any more: it is never called (moved by "a ship publishes
  // nothing", 30/11). The landing lands, says nothing about a release, and prints no previous release verdict.
  fs.rmSync(path.join(WORK, 'publisher-args'), {force: true});
  branch('change/no-release', 'docs/no-release.md', '# no release\n');
  const unreleased = q(['land', '--branch', 'change/no-release', '--owner', SESSION, '--checks', 'echo fixture-checks-ran'],
    {env: {WA_TEST_PUBLISH_FAIL: '1'}});
  check('a landing whose release could not be published still lands', unreleased.status === 0, unreleased.stdout + unreleased.stderr);
  check('and the publisher is still never called', !fs.existsSync(path.join(WORK, 'publisher-args')), 'publisher-args exists');
  check('a land prints no release verdict, its own or the previous landing\'s', !/release (for|failed|covered)/.test(unreleased.stdout), unreleased.stdout);
  check('main is the same commit the landing pushed',
    git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === git(CANONICAL, 'rev-parse', 'HEAD').trim());
}


// ---- 9. the preflight lane: a branch's checks, proved without the landing lease -----------------
function preflightLane() {
  const worktree = path.join(WORK, 'preflight-wt');
  git(CANONICAL, 'worktree', 'add', '-q', '-b', 'change/preflight', worktree, 'main');
  fs.writeFileSync(path.join(worktree, 'lua/core/preflight.lua'), 'return 2\n');
  git(worktree, 'add', '-A');
  git(worktree, 'commit', '-q', '-m', 'change/preflight: a change');
  const tip = git(worktree, 'rev-parse', 'HEAD').trim();
  const queueBefore = qJson(['status']);
  const run = q(['preflight', '--branch', 'change/preflight', '--owner', SESSION, '--checks', 'echo fixture-preflight-ran', '--lane', 'none', '--json']);
  check('a preflight runs the branch\'s checks on the branch\'s own tree', run.status === 0, run.stdout + run.stderr);
  const receipt = JSON.parse(run.stdout);
  check('the preflight names the tree it proved and the digest it recorded',
    receipt.tree === tip && /^[0-9a-f]{64}$/.test(receipt.digest) && receipt.recorded === true, JSON.stringify(receipt));
  check('it holds no landing lease while it runs or after it',
    queueBefore.holder === null && qJson(['status']).holder === null, JSON.stringify(qJson(['status']).holder));
  const db = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'), {readOnly: true});
  const proof = db.prepare('SELECT * FROM proofs WHERE tree=?').get(tip);
  const granted = db.prepare("SELECT COUNT(*) AS n FROM queue WHERE state='granted'").get();
  db.close();
  check('the proof is recorded for the tree the preflight ran on', proof && proof.verified_by === SESSION, JSON.stringify(proof));
  check('no landing row was made or held by a preflight', granted.n === 0, JSON.stringify(granted));
  // And the landing it was for now pays no rerun.
  const land = q(['land', '--branch', 'change/preflight', '--owner', SESSION, '--dry-run']);
  check('a landing of that branch reuses the preflight proof instead of rerunning the suite',
    land.status === 0 && /candidate tree [0-9a-f]{12} already proven .* by 11111111-2222-3333-4444-555555555555/.test(land.stdout)
      && /with no retest/.test(land.stdout), land.stdout + land.stderr);
  // A red preflight is the check's own result: exit 1, nothing recorded, and the landing pays for its own run.
  fs.writeFileSync(path.join(worktree, 'lua/core/preflight.lua'), 'return 3\n');
  git(worktree, 'add', '-A');
  git(worktree, 'commit', '-q', '-m', 'change/preflight: a second change');
  const red = q(['preflight', '--branch', 'change/preflight', '--owner', SESSION, '--lane', 'none',
    '--checks', 'echo "FAIL lua scripts/test-x.lua (exit 1): a real failure"; exit 1']);
  check('a preflight whose checks fail exits 1 (the check\'s result, not a refusal)', red.status === 1, `${red.status} ${red.stdout}${red.stderr}`);
  check('and records no proof for a tree it could not verify',
    /nothing was recorded/.test(red.stdout), red.stdout);
  const db2 = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'), {readOnly: true});
  const failed = db2.prepare('SELECT * FROM proofs WHERE tree=?').get(git(worktree, 'rev-parse', 'HEAD').trim());
  db2.close();
  check('a failed preflight left no proof behind', failed === undefined, JSON.stringify(failed));
  // A branch nobody has checked out: refusal, named, with the command that would make a worktree.
  const homeless = q(['preflight', '--branch', 'change/proven', '--owner', SESSION, '--lane', 'none']);
  check('a branch with no worktree is refused by name, not silently checked elsewhere',
    homeless.status === 75 && /preflight_worktree_required/.test(homeless.stderr), homeless.stderr);
  check('the refusal says how to make the worktree',
    /git -C .* worktree add/.test(homeless.stderr), homeless.stderr);
  git(CANONICAL, 'worktree', 'remove', '--force', worktree);
}


// ---- drift guards: the classifier and the checked-document list ---------------------------------
function classifierParity() {
  const paths = [
    'lua/core/agent.lua', 'lua/vendor/json.lua', 'docs/MEMORY.md', 'docs/ENVELOPE.md', 'tests/foo.rs',
    'ui/app.js', 'modules/x.wasm', 'skills/git-orchestrator/SKILL.md', 'skills/clean-disk/scripts/report.sh',
    'jobs/one.lua', 'benchmarks/x.mjs', 'review/notes.md', 'review-evidence/x.json', 'fixtures/data.json',
    'vault/keys.json', 'scripts/foo.sh', 'scripts/codemode-bundle.mjs', 'scripts/build-window.sh',
    'scripts/provision-codemode.sh', 'rust/wa-host/src/lib.rs', 'rust/Cargo.toml', 'wit/host.wit',
    'i', 'w', 'x', 'wit/i', 'iw',
    'AGENTS.md', 'README.md', 'LICENSE', 'lane-policy.json', 'DESIGN.md', 'config/node.json',
  ];
  const script = `source "${path.join(REPO, 'scripts/lib/node-binaries.sh')}"; while read -r p; do if wa_compiled_input "$p"; then echo "$p 1"; else echo "$p 0"; fi; done`;
  const shell = spawnSync('bash', ['-c', script], {input: paths.join('\n') + '\n', encoding: 'utf8'});
  check('the shell authority answered', shell.status === 0 && shell.stdout.trim().split('\n').length === paths.length, shell.stderr);
  const disagreements = [];
  for (const line of shell.stdout.trim().split('\n')) {
    const [file, answer] = line.split(' ');
    if (compiledInput(file) !== (answer === '1')) disagreements.push(`${file}: shell=${answer} js=${compiledInput(file) ? 1 : 0}`);
  }
  check('the compiled-inputs classifier agrees with scripts/lib/node-binaries.sh', disagreements.length === 0, disagreements.join(', '));

  check('only exact installer bridges skip compilation, never retesting',
    ['i', 'w'].every(p => !compiledInput(p) && testRelevant(p)) && ['x', 'wit/i', 'iw'].every(compiledInput), '');

  const promptDocs = fs.readFileSync(path.join(REPO, 'scripts/sync-prompt-docs.lua'), 'utf8');
  const instructions = fs.readFileSync(path.join(REPO, 'scripts/check-instructions.mjs'), 'utf8');
  const named = new Set();
  for (const match of promptDocs.matchAll(/"([A-Za-z0-9_./-]+\.md)"/g)) named.add(match[1]);
  for (const match of instructions.matchAll(/'([A-Za-z0-9_./-]+\.md)'/g)) named.add(match[1]);
  const unchecked = [...named].filter(file => !CHECK_INPUTS.has(file) && !/^(node_modules|docs\/reviews)/.test(file));
  check('every document a check reads is classified as able to change a check result',
    unchecked.length === 0, `missing from CHECK_INPUTS: ${unchecked.join(', ')}`);
  check('the checked-document list is itself test-relevant', [...CHECK_INPUTS].every(file => testRelevant(file)), '');

  // A root tree can resolve even when ls-tree cannot walk a missing dependency.
  const missing = spawnSync('git', ['-C', CANONICAL, 'mktree', '--missing'], {
    input: `040000 tree ${'1'.repeat(40)}\tmissing\n`, encoding: 'utf8',
  });
  let failure;
  try { treeDigest(CANONICAL, missing.stdout.trim()); } catch (error) { failure = error; }
  check('an unreadable subtree cannot yield a reusable (partial) digest',
    missing.status === 0 && failure?.code === 'git_failed' && failure.message.includes('ls-tree'), String(failure || missing.stderr));

  const docsOnly = {before: treeDigest(REPO, 'HEAD~5'), after: treeDigest(REPO, 'HEAD')};
  check('the digest is a fact about the tree, not about the diff (stable across re-reads)',
    treeDigest(REPO, 'HEAD').retest === treeDigest(REPO, 'HEAD').retest, '');
  check('the digest resolves to a tree', /^[0-9a-f]{40,64}$/.test(docsOnly.after.tree), docsOnly.after.tree);
}


await fx.run(async () => {
  fixture();
  await deltaClassification();
  preflightLane();
  classifierParity();
});
