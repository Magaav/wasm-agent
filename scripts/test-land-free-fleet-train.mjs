#!/usr/bin/env node
// LAND-FREE-FLEET, ITEM 2 (Victor 15/12): ordinary branches ride full trains; only the landing path rides alone.
//
// MEASURED on the lane's journal of 15/12: 10 of 23 requests touched the old TRAIN_ALONE rule and were sent alone, 8 of
// them only for scripts/fast*, scripts/lib/fast-rows.sh or scripts/ship-check.sh - the checks' own selection, which a
// train judges like any other change (the checks run once on the merged tip, a red rider is bisected out). This row
// drives the real lane runner (q-runner.mjs runTrain) against a scratch repository with three admitted requests:
//   * change/ordinary-a edits scripts/fast.sh (alone under the old rule), change/ordinary-b edits a Lua file;
//   * change/deploy-path edits scripts/deploy.sh - the landing path itself;
//   -> the two ordinary ones are handed over as ONE train, and the deploy one alone, in its own turn, saying why.
// WHAT IT CAN FAIL ON: a TRAIN_ALONE that still sends a check-selection change alone; one that lets deploy.sh ride; a
// runner that hands the ordinary two over one at a time.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {execFileSync} from 'node:child_process';

let checks = 0;
const fail = (m) => { console.error(`FAIL test-land-free-fleet-train: ${m}`); process.exit(1); };
const ok = (c, m) => { if (!c) fail(m); checks += 1; };

const {openJournal, submit} = await import('./lib/queue/journal.mjs');
const {runTrain} = await import('./q-runner.mjs');
const {noopStep} = await import('./lib/queue/steps.mjs');
const lq = await import('./lib/landing-queue.mjs');

const root = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'wa-land-train-'));
process.on('exit', () => { try { fs.rmSync(root, {recursive: true, force: true}); } catch { /* best effort */ } });
const git = (cwd, ...args) => execFileSync('git', ['-C', cwd, ...args], {encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
  env: {...process.env, GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@t', GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@t'}}).trim();
const origin = path.join(root, 'origin.git');
const canonical = path.join(root, 'canonical');
execFileSync('git', ['init', '-q', '--bare', '-b', 'main', origin]);
execFileSync('git', ['clone', '-q', origin, canonical], {stdio: 'ignore'});
for (const f of ['scripts/fast.sh', 'scripts/deploy.sh', 'lua/core/b.lua']) {
  fs.mkdirSync(path.join(canonical, path.dirname(f)), {recursive: true});
  fs.writeFileSync(path.join(canonical, f), 'base\n');
}
git(canonical, 'add', '.'); git(canonical, 'commit', '-qm', 'base'); git(canonical, 'push', '-q', 'origin', 'HEAD:main');
const branch = (name, file) => {
  git(canonical, 'checkout', '-qb', name, 'origin/main');
  fs.writeFileSync(path.join(canonical, file), `${name}\n`);
  git(canonical, 'commit', '-qam', name);
  const sha = git(canonical, 'rev-parse', 'HEAD');
  git(canonical, 'checkout', '-q', '--detach', 'origin/main');
  return sha;
};

const db = openJournal(path.join(root, 'journal.db'));
const req = {};
for (const [name, file] of [['change/ordinary-a', 'scripts/fast.sh'], ['change/ordinary-b', 'lua/core/b.lua'], ['change/deploy-path', 'scripts/deploy.sh']]) {
  req[name] = submit(db, {branch: name, sha: branch(name, file), mission: 'fleet', note: 'owner:s1'}).id;
}
// The steps record what the runner handed over: each member's train (who it was started with). Nothing is pushed.
const handed = [];
const steps = {
  merge: async ({request, train}) => { handed.push({branch: request.branch, with: train ? train.with : []}); return {ok: true, detail: 'merged (stub)'}; },
  rows: noopStep('rows'),
  push: async () => ({ok: true, mainSha: 'stub'}),
};
const lines = [];
const log = (line) => lines.push(line);

const first = await runTrain(db, {canonical, steps, log, staggerMs: 0});
const said = `lane log:\n${lines.join('\n')}\nhanded: ${JSON.stringify(handed)}`;
const members = (first && first.members ? first.members : []).map(m => m.branch);
ok(members.join(' ') === 'change/ordinary-a change/ordinary-b', `the two ordinary branches ride ONE train - a scripts/fast.sh change too (got ${members.join(' ')})\n${said}`);
ok(handed.some(h => h.branch === 'change/ordinary-a' && h.with.includes('change/ordinary-b')), `...each is told the other (--train-with)\n${said}`);
ok(lines.some(l => new RegExp(`#${req['change/deploy-path']} change/deploy-path: not with #${req['change/ordinary-a']}: it touches the landing path`).test(l)),
  `...and the deploy.sh one is not with them, saying why\n${said}`);
ok((first.members || []).every(m => m.outcome === 'landed'), `...both land (stub)\n${said}`);

lines.length = 0; handed.length = 0;
const second = await runTrain(db, {canonical, steps, log, staggerMs: 0});
const said2 = `lane log:\n${lines.join('\n')}\nhanded: ${JSON.stringify(handed)}`;
ok(second && second.members.length === 1 && second.members[0].branch === 'change/deploy-path' && second.outcome === 'landed',
  `the landing-path branch lands alone in its own turn\n${said2}`);
ok(lines.some(l => /change\/deploy-path: handed over alone: it touches the landing path/.test(l)), `...saying why\n${said2}`);
ok((await runTrain(db, {canonical, steps, log})) === null, 'and then nothing is left');

// The rule itself, at its edges: what decides HOW a train lands rides alone; the checks' selection rides.
for (const p of ['scripts/landing-queue.mjs', 'scripts/lib/landing-queue.mjs', 'scripts/q-runner.mjs', 'scripts/lib/queue/steps.mjs',
  'scripts/lib/lane-lease.mjs', 'scripts/lane-owner.mjs', 'scripts/deploy.sh', 'rust/wa-sentinel/src/main.rs']) ok(lq.TRAIN_ALONE.test(p), `${p} rides alone`);
for (const p of ['scripts/fast.sh', 'scripts/ship-check.sh', 'scripts/lib/fast-rows.sh', 'scripts/required-rows.sh', 'scripts/lib/ship-select.mjs',
  'lua/core/b.lua']) ok(!lq.TRAIN_ALONE.test(p), `${p} rides a train`);
// ...and the check table's landing path is unchanged: the checks a landing-path change selects still include them.
ok(lq.LANDING_PATH && lq.LANDING_PATH.test('scripts/fast.sh') && lq.LANDING_PATH.test('scripts/lib/ship-select.mjs'), 'the check table still calls fast.sh and ship-select the landing path (LANDING_PATH)');
db.close();
console.log(`land-free-fleet-train: ${checks} checks ok`);
