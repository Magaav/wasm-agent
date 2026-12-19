#!/usr/bin/env node
// The deploy side of the queue: a pin that waits for a landing and holds the commit it was pinned at, the deploy
// gate that refuses a tree no deploy can install before anything is pushed, and the guard that every workspace
// scripts/deploy.sh builds --locked is one the gate covers.
//
// Row: `check landing-queue-deploy node scripts/test-landing-queue-deploy.mjs` (scripts/fast.sh). Every part builds its own fixture
// repository, ledger and home (scripts/lib/landing-queue-fixture.mjs), so the parts run in parallel and share nothing.
import fs from 'node:fs';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {DatabaseSync} from 'node:sqlite';
import {DEPLOY_WORKSPACES, checkCompiledInputs} from './lib/deploy-gate.mjs';
import {createQueueFixture, detachUnderWaCli} from './lib/landing-queue-fixture.mjs';

await detachUnderWaCli(import.meta.url);
const fx = createQueueFixture({part: 'deploy'});
const {REPO, WORK, ORIGIN, CANONICAL, SESSION, check, git, q, rowIdOf, lander, waitFor, release, fixture, branch} = fx;

// ---- 7. a deploy pins the commit it builds; a landing can move on afterwards --------------------
async function deployPin() {
  // A lander in progress first: the pin must wait for it, not resolve under it.
  const holder = lander(['acquire', '--branch', 'change/pin-holder', '--owner', SESSION, '--wait-seconds', '60']);
  const holderId = rowIdOf(await waitFor(holder, /GRANTED/, 'the pin fixture holder'));
  const pinner = lander(['pin', '--commit', 'HEAD', '--owner', SESSION, '--pin-dir', path.join(WORK, 'pins')]);
  const waiting = await waitFor(pinner, /waiting: position 1 of 2/, 'the deploy pin to queue behind the landing');
  check('a deploy pin names the landing it waits for', /holder #\d+ .*change\/pin-holder/.test(waiting), waiting);
  check('the pin has not resolved while the landing holds', !/pinned/.test(pinner.out), pinner.out);
  release(holderId);
  const granted = await waitFor(pinner, /pinned [0-9a-f]{12} at/, 'the pin to be granted after the landing');
  check('the pin ends its own lease and says the canonical tree is free again',
    /the lease is released and a landing may proceed/.test(granted), granted);
  await pinner.ended;
  check('the pin exits 0', pinner.code === 0, String(pinner.code));

  const pinned = JSON.parse((q(['pin', '--commit', 'HEAD', '--owner', SESSION, '--pin-dir', path.join(WORK, 'pins'), '--json']).stdout));
  check('a second pin reports its path and commit', /^[0-9a-f]{40,64}$/.test(pinned.commit) && fs.existsSync(pinned.pin), JSON.stringify(pinned));
  check('the pinned tree is detached at exactly the commit',
    git(pinned.pin, 'rev-parse', 'HEAD').trim() === pinned.commit,
    git(pinned.pin, 'rev-parse', 'HEAD').trim());
  // A landing after the pin moves main. The pin must not move with it: that is the whole point.
  fs.writeFileSync(path.join(CANONICAL, 'docs', 'after-pin.md'), '# after pin\n');
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', 'docs: a landing after the pin');
  git(CANONICAL, 'push', '-q', 'origin', 'main');
  check('a landing moved main after the pin', git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() !== pinned.commit);
  check('the pinned build tree still holds the commit it was pinned at',
    git(pinned.pin, 'rev-parse', 'HEAD').trim() === pinned.commit);
  check('the pin is recorded as a deploy row, not a landing',
    /deploy-pin branch deploy\/[0-9a-f]{12}/.test(q(['history', '--limit', '20']).stdout), q(['history', '--limit', '20']).stdout);
  // The sentinel runs a deploy with NO harness session in the environment: the pin is the machine's
  // claim, not a person's landing. Requiring a session there refused every build deploy with
  // `deploy_pin_failed: owner_required` (measured 2026-11-11 02:07 on wasm_the_first).
  const machine = q(['pin', '--commit', 'HEAD', '--pin-dir', path.join(WORK, 'pins'), '--json']);
  check('a pin with no harness session succeeds (the sentinel deploy case)', machine.status === 0, machine.stdout + machine.stderr);
  const machineDb = new DatabaseSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'queue.sqlite'), {readOnly: true});
  const machineRow = machineDb.prepare('SELECT owner,owner_source,state FROM queue WHERE id=?').get(Number(JSON.parse(machine.stdout || '{}').id));
  machineDb.close();
  check('the machine pin is owned by deploy@, not by a session',
    machineRow && /^deploy@/.test(machineRow.owner) && machineRow.owner_source === 'deploy' && machineRow.state === 'pinned', JSON.stringify(machineRow));
}


// ---- 8. the deploy gate: a tree no deploy can install is refused before the push ----------------
//
// The failure this covers, measured 2026-11-11: `rust/wa-sentinel` is its own cargo workspace with its
// own lock, a crate it builds gained an edge, the sentinel's lock was not updated in the landing, and
// `scripts/deploy.sh`'s `cargo build --release --offline --locked --manifest-path
// wa-sentinel/Cargo.toml` then refused every deploy of main. The fix was a second landing. This fixture
// is that tree: a coherent base, then one branch that adds the edge without the lock, then the same
// branch with the lock updated.
const cargoAvailable = spawnSync('cargo', ['--version'], {encoding: 'utf8'}).status === 0;
function rustWorkspace(staleSentinelLock) {
  const write = (file, text) => {
    fs.mkdirSync(path.dirname(path.join(CANONICAL, file)), {recursive: true});
    fs.writeFileSync(path.join(CANONICAL, file), text);
  };
  write('rust/Cargo.toml', '[workspace]\nmembers = ["wa-host", "nothing"]\nresolver = "2"\n');
  write('rust/wa-host/Cargo.toml', '[package]\nname = "wa-host"\nversion = "0.1.0"\nedition = "2021"\n');
  write('rust/wa-host/src/lib.rs', 'pub fn nothing() {}\n');
  write('rust/nothing/Cargo.toml', '[package]\nname = "nothing"\nversion = "0.1.0"\nedition = "2021"\n');
  write('rust/nothing/src/lib.rs', '');
  // The sentinel's own workspace: the deploy builds it with --locked exactly like this.
  write('rust/wa-sentinel/Cargo.toml', '[package]\nname = "wa-sentinel"\nversion = "0.1.0"\nedition = "2021"\n\n'
    + `[workspace]\n\n[dependencies]\n${staleSentinelLock ? '' : 'nothing = { path = "../nothing" }\n'}`);
  write('rust/wa-sentinel/src/main.rs', 'fn main() {}\n');
  write('components.lock', 'graph = 1\nhooks = 1\n');
  for (const dir of ['rust', 'rust/wa-sentinel']) {
    const lock = spawnSync('cargo', ['generate-lockfile', '--offline'], {cwd: path.join(CANONICAL, dir), encoding: 'utf8'});
    if (lock.status !== 0) return false;
  }
  if (staleSentinelLock) {
    // The incident: the edge arrives, the sentinel's lock stays as it was.
    write('rust/wa-sentinel/Cargo.toml', '[package]\nname = "wa-sentinel"\nversion = "0.1.0"\nedition = "2021"\n\n'
      + '[workspace]\n\n[dependencies]\nnothing = { path = "../nothing" }\n');
  }
  return true;
}
function branchWith(name, prepare) {
  git(CANONICAL, 'checkout', '-q', '-b', name, 'main');
  const ok = prepare();
  git(CANONICAL, 'add', '-A');
  git(CANONICAL, 'commit', '-q', '-m', `${name}: a change`);
  git(CANONICAL, 'checkout', '-q', 'main');
  return ok;
}
function deployGateRefusals() {
  // Components first: no cargo, no clock, and it is one of the deploy's own refusals
  // (`component_lock_incomplete` - every host.graph_* call runs the pinned component).
  branchWith('change/no-graph', () => {
    fs.writeFileSync(path.join(CANONICAL, 'components.lock'), 'hooks = 1\n');
  });
  const before = git(ORIGIN, 'rev-parse', 'refs/heads/main').trim();
  const refused = q(['land', '--branch', 'change/no-graph', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a landing whose components.lock drops graph is refused', refused.status === 75, refused.stdout + refused.stderr);


  check('the refusal is named undeployable and quotes the deploy rule it breaks',
    /undeployable/.test(refused.stderr) && /component_lock_incomplete/.test(refused.stderr), refused.stderr);
  check('the deploy gate names what it refused, check by check',
    /deploy gate REFUSED \(.*components=refused/.test(refused.stdout), refused.stdout);
  check('an undeployable merge is rolled back and nothing is pushed',
    git(CANONICAL, 'rev-parse', 'HEAD').trim() === before && git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === before,
    `${git(CANONICAL, 'rev-parse', 'HEAD').trim()} vs ${before}`);
  check('the deploy-gate refusal is in the durable log',
    /undeployable: .*component_lock_incomplete/.test(q(['history', '--limit', '20']).stdout), q(['history', '--limit', '20']).stdout);

  if (!cargoAvailable) {
    console.log('SKIP deploy gate: no cargo on this machine, so the lock the deploy builds --locked cannot be checked here');
    return;
  }
  // The sentinel's lock: the measured 2026-11-11 failure.
  const made = branchWith('change/stale-sentinel-lock', () => rustWorkspace(true));  if (!made) {
    console.log('SKIP deploy gate: cargo could not generate a fixture lock offline here');
    return;
  }
  const stale = q(['land', '--branch', 'change/stale-sentinel-lock', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a landing that leaves the sentinel lock stale is refused before the push', stale.status === 75, stale.stdout + stale.stderr);
  check('the refusal names the workspace whose --locked build would fail',
    /undeployable/.test(stale.stderr) && /rust\/wa-sentinel\/Cargo\.toml/.test(stale.stderr), stale.stderr);
  check('it says why a deploy of this tree cannot work, in the deploy\'s own words',
    /--locked/.test(stale.stderr) && /lock/.test(stale.stderr), stale.stderr);
  check('the lock refusal is rolled back too, and main did not move',
    git(ORIGIN, 'rev-parse', 'refs/heads/main').trim() === before);

  // The same branch with the lock updated lands, and the gate's own line is in the log.
  branchWith('change/fresh-sentinel-lock', () => rustWorkspace(false));
  const landed = q(['land', '--branch', 'change/fresh-sentinel-lock', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('the same tree lands once the lock is coherent', landed.status === 0, landed.stdout + landed.stderr);
  check('a landing reports the deploy gate per check',
    /deploy gate ok \(.*lockfile rust\/wa-sentinel\/Cargo\.toml=ok.*pin=ok/.test(landed.stdout), landed.stdout);
  check('the gate result is recorded, not only printed',
    /#\d+ deploy-gate: deploy gate ok/.test(q(['history', '--limit', '20']).stdout), q(['history', '--limit', '20']).stdout);
  check('the pinned worktree the pin check made is gone again', !fs.existsSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'pin-check'))
    || fs.readdirSync(path.join(CANONICAL, '.git', 'wa-landing-queue', 'pin-check')).length === 0);

  // The compiled-inputs classification: the deploy's shell function decides what a release's
  // `compiled_inputs=` digest covers, so a tree whose two classifiers disagree is refused by name
  // (a release could otherwise cover a commit that is not its build).
  branchWith('change/classifier-drift', () => {
    fs.mkdirSync(path.join(CANONICAL, 'scripts', 'lib'), {recursive: true});
    fs.writeFileSync(path.join(CANONICAL, 'scripts', 'lib', 'node-binaries.sh'),
      'wa_compiled_input() { case "$1" in docs/*) return 1 ;; *) return 0 ;; esac; }\n'
      + 'wa_compiled_inputs_digest() { printf "fixture-digest\\n"; }\n');
  });
  const drift = q(['land', '--branch', 'change/classifier-drift', '--owner', SESSION, '--checks', 'echo fixture-checks-ran']);
  check('a tree whose compiled-input classifiers disagree is refused', drift.status === 75, drift.stdout + drift.stderr);
  check('and the refusal names the paths they disagree about',
    /undeployable/.test(drift.stderr) && /deploy-only lua\/core\/x\.lua|queue-only/.test(drift.stderr), drift.stderr);
}


// ---- one owner: the repository's own tree passes the gate's compiled-inputs check ---------------
// The fixture above proves the gate REFUSES a disagreement; this proves the real tree has none. Measured
// 14/12: change/fleet-lane-proto edited the shell rule only (rust/wa-engine/ is not a node input) and the
// lane refused it with "queue-only rust/wa-engine/..." (16 paths). The rule now has one owner
// (WA_COMPILED_INPUT_RULES in scripts/lib/node-binaries.sh) and the queue reads it, so this check fails
// on a tree whose two readers disagree and passes on one where they cannot.
function repositoryClassifiersAgree() {
  const commit = spawnSync('git', ['-C', REPO, 'rev-parse', 'HEAD'], {encoding: 'utf8'}).stdout.trim();
  const result = checkCompiledInputs({root: REPO, commit});
  check('the repository\'s own tree passes the deploy gate\'s compiled-inputs check', result.state === 'ok', JSON.stringify(result));
  check('and the queue\'s side was the tree\'s own reader, not the lane fallback', /the queue's rule from the tree/.test(result.detail || ''), result.detail);
  const queue = fs.readFileSync(path.join(REPO, 'scripts/lib/landing-queue.mjs'), 'utf8');
  check('the queue carries no copy of the rule (it reads WA_COMPILED_INPUT_RULES)',
    /WA_COMPILED_INPUT_RULES/.test(queue) && !/\(lua\|docs\|tests\|ui\|/.test(queue));
}


// ---- drift guard: every --locked workspace a deploy builds is in the deploy gate --------------
function deployWorkspaceGuard() {
  const deploy = fs.readFileSync(path.join(REPO, 'scripts/deploy.sh'), 'utf8');
  const built = new Set();
  for (const match of deploy.matchAll(/cargo build[^\n]*--locked[^\n]*--manifest-path[=\s]+([^\s)"']+)/g)) {
    built.add(match[1]);
  }
  // deploy.sh builds the sentinel from `rust/` (`cd rust && cargo build ... --manifest-path
  // wa-sentinel/Cargo.toml`), so a manifest it names is relative to that directory: try both spellings
  // before saying the gate does not cover it.
  const covered = manifest => DEPLOY_WORKSPACES.includes(manifest)
    || DEPLOY_WORKSPACES.includes(manifest.replace(/^\.\//, ''))
    || DEPLOY_WORKSPACES.includes(`rust/${manifest.replace(/^\.\//, '')}`);
  check('the guard found the deploy\'s --locked builds to compare against', built.size > 0,
    'no `cargo build ... --locked ... --manifest-path` in scripts/deploy.sh: the guard would pass vacuously');
  const missing = [...built].filter(manifest => !covered(manifest));
  check('the deploy gate covers every workspace scripts/deploy.sh builds --locked',
    missing.length === 0, `not in DEPLOY_WORKSPACES: ${missing.join(', ')} (built: ${[...built].join(', ')})`);
}


await fx.run(async () => {
  fixture();
  await deployPin();
  deployGateRefusals();
  deployWorkspaceGuard();
  repositoryClassifiersAgree();
});
