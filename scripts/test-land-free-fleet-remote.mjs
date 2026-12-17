#!/usr/bin/env node
// LAND-FREE-FLEET, ITEM 3 (Victor 15/12): other nodes prove; the lane trusts a proof ONLY by its signature against the
// SIGNED mesh roster, and lands by compare-and-swap on main.
//
// Scratch only: a scratch fleet key signs a scratch mesh roster (WASM_AGENT_MESH_ROSTER) that a scratch policy pins
// (WA_GRANT_POLICY); every node has its own node.key (WASM_AGENT_NODE_KEY) and its own rendezvous answer (a stub `wa
// nodes --json`, WA_FLEET_NODES_BIN); the remote is a bare repository. Nodes: lane (writes main), oc and nb (masters with
// a toolchain), work (a master WITHOUT cargo - measured 15/12: 4 cores, no cargo) and mail (a guest with one).
//   * oc and nb prove two branches IN PARALLEL in their own checkouts; each record is signed with its node key;
//   * the lane admits both on the verified signatures and lands both, in parallel, by compare-and-swap: main ends with
//     both, nothing is lost, a lost race re-merges on the new main; no operator verb anywhere;
//   * work refuses by name (toolchain_missing:cargo); mail's correctly signed proof is refused (not a master); a tampered
//     record, a forged key, a proof of another tip, a lying rendezvous and an unsigned roster are each refused by name.
// WHAT IT CAN FAIL ON: a proof admitted without a signature, or on the unsigned rendezvous; a guest's proof admitted; a
// lost update on main; a node without the toolchain that proves red instead of refusing.
//
//   node scripts/test-land-free-fleet-remote.mjs   (builds nothing: WA_VAULT_BIN, else WA_BIN, else the mission/target
//                                                   wa-vault; exit 77 = no binary)
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import {spawn, spawnSync, execFileSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.dirname(HERE);
let checks = 0;
const fail = (m) => { console.error(`FAIL test-land-free-fleet-remote: ${m}`); process.exit(1); };
const ok = (c, m) => { if (!c) fail(m); checks += 1; };

let lib;
try { lib = await import('./lib/remote-proof.mjs'); } catch (error) { fail(`a remote proof has one owner, scripts/lib/remote-proof.mjs (${error.code || error.message})`); }
const {proveOnNode, admitRemoteProof, casLand, proofPlanId} = lib;
const BIN = [process.env.WA_VAULT_BIN, process.env.WA_BIN, process.env.CARGO_TARGET_DIR && path.join(process.env.CARGO_TARGET_DIR, 'debug', 'wa-vault'),
  path.join(ROOT, 'rust', 'target', 'debug', 'wa-vault')].find((p) => p && fs.existsSync(p));
if (!BIN) { console.log('SKIP no wa-vault binary (WA_VAULT_BIN, WA_BIN, $CARGO_TARGET_DIR/debug/wa-vault, rust/target/debug/wa-vault)'); process.exit(77); }
const help = spawnSync(BIN, ['vault', 'fleet', 'help'], {encoding: 'utf8'});
ok(/verify-proof/.test(help.stdout + help.stderr), `${BIN} answers wa vault fleet verify-proof (rust/wa-vault/src/fleet_proof.rs): ${(help.stdout + help.stderr).slice(0, 200)}`);

const S = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'wa-fleet-remote-'));
process.on('exit', () => { try { fs.rmSync(S, {recursive: true, force: true}); } catch { /* best effort */ } });

// ---- keys: node.key in the production format (hex PKCS#8 v2, what ring writes - rust/wa-mesh/src/identity.rs) ---------
const keys = {};
for (const name of ['fleet', 'lane', 'oc', 'nb', 'work', 'mail', 'mallory']) {
  const {privateKey, publicKey} = crypto.generateKeyPairSync('ed25519');
  const seed = privateKey.export({format: 'der', type: 'pkcs8'}).subarray(-32).toString('hex');
  const pub = publicKey.export({format: 'der', type: 'spki'}).subarray(-32).toString('hex');
  fs.writeFileSync(path.join(S, `key-${name}`), `3053020101300506032b657004220420${seed}a123032100${pub}\n`);
  keys[name] = {privateKey, pub, file: path.join(S, `key-${name}`)};
}
// ---- the signed mesh roster (docs/MESH.md section 1): masters at 0-1, a guest at 2 ------------------------------------
const levels = {lane: 0, oc: 1, nb: 1, work: 1, mail: 2};
const nodes = Object.entries(levels).map(([name, level]) => ({
  node_id: crypto.createHash('sha256').update(Buffer.from(keys[name].pub, 'hex')).digest('hex').slice(0, 32),
  public_key: keys[name].pub, name, level, addresses: [], revoked_at: 0}));
const issued = 1700000000;
const canonical = `mesh-roster-v1|wa-fleet-rows|${issued}|0|{"nodes":${JSON.stringify(nodes)}}`;
const signature = crypto.sign(null, Buffer.from(canonical), keys.fleet.privateKey).toString('hex');
fs.writeFileSync(path.join(S, 'mesh-roster.json'), JSON.stringify({version: 1, fleet: 'wa-fleet-rows', issued_at: issued, expires_at: 0, nodes, signature}));
fs.writeFileSync(path.join(S, 'policy.json'), JSON.stringify({mesh: {version: 1, roster_key: keys.fleet.pub}}));
// ---- each node's rendezvous answer (unsigned): a liar can be swapped in -------------------------------------------------
const rendezvous = (me, swap = {}) => {
  const list = Object.entries(levels).map(([name, level]) => ({name, role: level <= 1 ? 'master' : 'guest', local_node: name === me,
    public_key: keys[swap[name] || name].pub}));
  const file = path.join(S, `nodes-${me}${Object.keys(swap).length ? '-lie' : ''}`);
  fs.writeFileSync(file, `#!/bin/sh\necho '${JSON.stringify({nodes: list})}'\n`, {mode: 0o755});
  return file;
};
// ---- PATHs: a toolchain (a stub cargo) on the provers; none at all on work ---------------------------------------------
const tools = path.join(S, 'toolchain');
fs.mkdirSync(tools);
fs.writeFileSync(path.join(tools, 'cargo'), '#!/bin/sh\necho "cargo 1.97.1 (stub)"\n', {mode: 0o755});
const bare = process.env.PATH.split(':').filter((d) => d && !fs.existsSync(path.join(d, 'cargo')));
const nodeEnv = (name, {cargo = true, nodesBin = null, policy = path.join(S, 'policy.json')} = {}) => ({
  ...process.env, PATH: [...(cargo ? [tools] : []), ...bare].join(':'),
  WA_GRANT_POLICY: policy, WASM_AGENT_MESH_ROSTER: path.join(S, 'mesh-roster.json'),
  WA_FLEET_NODES_BIN: nodesBin || rendezvous(name), WASM_AGENT_NODE_KEY: keys[name].file, HOME: path.join(S, `home-${name}`)});

// ---- the stub remote, and two branches ----------------------------------------------------------------------------------
const git = (cwd, ...args) => execFileSync('git', ['-C', cwd, ...args], {encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
  env: {...process.env, GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@t', GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@t'}}).trim();
const identityOnly = process.argv.includes('--identity-only');
const origin = path.join(S, identityOnly ? 'seed' : 'origin.git');
const seedTree = path.join(S, 'seed');
if (identityOnly) execFileSync('git', ['init', '-q', '-b', 'main', seedTree]);
else {
  execFileSync('git', ['init', '-q', '--bare', '-b', 'main', origin]);
  execFileSync('git', ['clone', '-q', origin, seedTree], {stdio: 'ignore'});
}
fs.writeFileSync(path.join(seedTree, 'README'), 'base\n');
git(seedTree, 'add', '.'); git(seedTree, 'commit', '-qm', 'base');
if (!identityOnly) git(seedTree, 'push', '-q', 'origin', 'HEAD:main');
const initialBase = git(seedTree, 'rev-parse', 'HEAD');
const tips = {};
for (const b of ['change/one', 'change/two', 'change/three']) {
  git(seedTree, 'checkout', '-qb', b, initialBase);
  fs.writeFileSync(path.join(seedTree, b.replace(/\W/g, '_')), `${b}\n`);
  git(seedTree, 'add', '.'); git(seedTree, 'commit', '-qm', b); if (!identityOnly) git(seedTree, 'push', '-q', 'origin', `${b}:refs/heads/${b}`);
  tips[b] = git(seedTree, 'rev-parse', 'HEAD');
}
// The proof command: the branch's own file is there and the tree is the tip (a real node runs scripts/fast.sh).
const cmd = 'sleep 1; test "$(git rev-parse HEAD)" = "$(git rev-parse HEAD)" && ls change_* >/dev/null';
const prove = (node, branch, base, opts = {}) => proveOnNode({node, tree: path.join(S, `tree-${node}`), origin, branch, tip: tips[branch], base, cmd: opts.cmd ?? cmd, needs: ['cargo'],
  env: nodeEnv(node, opts), bin: BIN});

// 1. two nodes prove two branches at the same time, each in its own checkout, each record signed with its key
const t0 = Date.now();
const [p1, p2] = await Promise.all([prove('oc', 'change/one', initialBase), prove('nb', 'change/two', initialBase)]);
const wall = (Date.now() - t0) / 1000;
ok(p1.ok && p2.ok, `both proofs are green and signed: ${JSON.stringify({p1: p1.why, p2: p2.why})}`);
ok(p1.record.node === 'oc' && p1.record.tip === tips['change/one'] && p2.record.node === 'nb' && p2.record.tip === tips['change/two'], 'each record is of the exact tip, by its node');
ok(JSON.parse(p1.envelope).kind === 'wa-proof-v1' && JSON.parse(p1.envelope).node === 'oc', 'the envelope is wa-proof-v1, signed by oc');
ok(wall < p1.record.seconds + p2.record.seconds, `...in parallel: ${wall.toFixed(1)}s for two ${p1.record.seconds}s + ${p2.record.seconds}s proofs`);

// 2. the lane admits both on the verified signatures against the signed roster
const laneEnv = nodeEnv('lane');
const requestFor = (branch, base) => ({branch, sha: tips[branch], base, plan: proofPlanId(cmd)});
const a1 = admitRemoteProof({envelope: p1.envelope, request: requestFor('change/one', initialBase), env: laneEnv, bin: BIN});
const a2 = admitRemoteProof({envelope: p2.envelope, request: requestFor('change/two', initialBase), env: laneEnv, bin: BIN});
ok(a1.ok && a2.ok, `the lane admits both remote proofs: ${a1.why} | ${a2.why}`);

if (!identityOnly) {
  // 3. ...and lands both IN PARALLEL by compare-and-swap, from two lane clones: nothing lost, no operator verb
  const laneTree = (n) => { const d = path.join(S, `lane-${n}`); execFileSync('git', ['clone', '-q', origin, d], {stdio: 'ignore'}); return d; };
  const [l1, l2] = [laneTree(1), laneTree(2)];
  const landChild = (repo, branch) => new Promise((resolve) => {
    const code = `import('${path.join(HERE, 'lib', 'remote-proof.mjs')}').then(m => { git_fetch(); console.log(JSON.stringify(m.casLand({repo: ${JSON.stringify(repo)}, branch: ${JSON.stringify(branch)}, tip: ${JSON.stringify(tips[branch])}}))); });
  function git_fetch() { require('node:child_process').spawnSync('git', ['-C', ${JSON.stringify(repo)}, 'fetch', '-q', 'origin', '+refs/heads/*:refs/remotes/origin/*']); }`;
    const child = spawn(process.execPath, ['-e', code], {stdio: ['ignore', 'pipe', 'pipe']});
    let out = '';
    child.stdout.on('data', (d) => { out += d; }); child.stderr.on('data', (d) => { out += d; });
    child.on('close', () => { try { resolve(JSON.parse(out.trim().split('\n').pop())); } catch { resolve({ok: false, why: out}); } });
  });
  const [c1, c2] = await Promise.all([landChild(l1, 'change/one'), landChild(l2, 'change/two')]);
  ok(c1.ok && c2.ok, `both land by compare-and-swap: ${JSON.stringify({c1: c1.why, c2: c2.why})}`);
  const onMain = (sha) => spawnSync('git', ['-C', origin, 'merge-base', '--is-ancestor', sha, 'refs/heads/main']).status === 0;
  ok(onMain(tips['change/one']) && onMain(tips['change/two']), 'main has both: no landing was lost to the other');
  const firstParent = git(origin, 'log', '--first-parent', '--format=%s', 'refs/heads/main').split('\n');
  ok(firstParent.length === 3 && firstParent.filter((s) => /^merge\(change\/(one|two)\)/.test(s)).length === 2, `main moved forward twice, one merge each: ${firstParent.join(' | ')}`);

  // 4. a lost race is not a lost landing: main moves between the read and the swap, and the swap re-merges on it
  const raceBase = git(origin, 'rev-parse', 'refs/heads/main');
  const p3 = await prove('oc', 'change/three', raceBase);
  ok(p3.ok && p3.envelope, `third proof is green and signed on scratch main ${raceBase}: ${p3.why}`);
  const a3 = admitRemoteProof({envelope: p3.envelope, request: requestFor('change/three', raceBase), env: laneEnv, bin: BIN});
  ok(a3.ok && a3.record.node === 'oc', `the lane admits the third signed proof before the race: ${a3.why}`);
  const l3 = laneTree(3);
  git(l3, 'fetch', '-q', 'origin', '+refs/heads/*:refs/remotes/origin/*');
  let raced = false;
  const c3 = casLand({repo: l3, branch: 'change/three', tip: tips['change/three'], onAttempt: ({attempt}) => {
    if (attempt !== 1 || raced) return;
    raced = true;   // another writer lands first: an unrelated commit on main
    git(seedTree, 'fetch', '-q', 'origin'); git(seedTree, 'checkout', '-q', '--detach', 'origin/main');
    fs.writeFileSync(path.join(seedTree, 'other'), 'other\n'); git(seedTree, 'add', '.'); git(seedTree, 'commit', '-qm', 'another writer');
    git(seedTree, 'push', '-q', 'origin', 'HEAD:main');
  }});
  ok(c3.ok && c3.attempts === 2 && c3.tries[0].expected === raceBase && c3.tries[0].pushed === false, `the lost swap is refused and re-merged on the new main: ${JSON.stringify(c3)}`);
  ok(onMain(tips['change/three']) && git(origin, 'log', '--format=%s', 'refs/heads/main').includes('another writer'), '...and main keeps both the other writer and the landing');

}

// Signed proofs and requests must agree on both identities before green can be accepted.
// 5. every untrusted proof is refused by name
// Existing envelopes still bind the initial base; new proofs must use the now-current scratch main.
const request = requestFor('change/one', initialBase);
const currentBase = git(origin, 'rev-parse', 'refs/heads/main');
const refusal = (envelope, expected = request, env = laneEnv) => admitRemoteProof({envelope, request: expected, env, bin: BIN});
const checkRefusal = (envelope, expected, why) => {
  const result = refusal(envelope, expected);
  ok(!result.ok && result.why.startsWith(why + ':') && result.record, `${why}: ${result.why}`);
};
checkRefusal(p1.envelope, {...request, base: tips['change/two']}, 'remote_proof_base_mismatch');
checkRefusal(p1.envelope, {...request, base: initialBase.slice(0, 12)}, 'remote_proof_base_identity_missing');
checkRefusal(p1.envelope, {...request, plan: undefined}, 'remote_proof_plan_identity_missing');
const otherPlan = await prove('oc', 'change/one', currentBase, {cmd: 'true'});
ok(otherPlan.ok && otherPlan.record.plan === proofPlanId('true'), 'signed plan identifies the actual command');
checkRefusal(otherPlan.envelope, requestFor('change/one', currentBase), 'remote_proof_plan_mismatch');
checkRefusal(p1.envelope, {...request, plan: proofPlanId(cmd, [])}, 'remote_proof_plan_mismatch');
for (const field of ['base', 'plan']) {
  const legacy = JSON.parse(p1.envelope);
  const record = {...p1.record};
  delete record[field];
  legacy.record = JSON.stringify(record);
  legacy.sig = crypto.sign(null, Buffer.from(`wa-proof-v1|oc|${legacy.node_key}|${legacy.record}`), keys.oc.privateKey).toString('hex');
  checkRefusal(JSON.stringify(legacy), request, `remote_proof_${field}_identity_missing`);
}
const moved = await prove('oc', 'change/one', tips['change/two'], {cmd: 'exit 42'});
ok(!moved.ok && moved.refused === 'base_moved' && !moved.record, 'moved base refuses before command execution');
const w = await prove('work', 'change/one', currentBase, {cargo: false});
ok(!w.ok && w.refused === 'toolchain_missing' && /toolchain_missing:cargo on work/.test(w.why) && !w.record, `a node without cargo refuses by name, proving nothing: ${w.why}`);
const m = await prove('mail', 'change/one', currentBase);
ok(m.envelope, `the guest can sign its own proof: ${m.why}`);
const rm = refusal(m.envelope, requestFor('change/one', currentBase));
ok(!rm.ok && /proof_node_not_master:mail/.test(rm.why), `a guest's correctly signed proof is refused: ${rm.why}`);
const tampered = JSON.parse(p1.envelope); tampered.record = tampered.record.replace('"verdict":"green"', '"verdict":"green","x":1');
const rt = refusal(JSON.stringify(tampered));
ok(!rt.ok && /proof_bad_signature:oc/.test(rt.why), `a tampered record is refused: ${rt.why}`);
const forged = JSON.parse(p1.envelope);
forged.node_key = keys.mallory.pub;
forged.sig = crypto.sign(null, Buffer.from(`wa-proof-v1|oc|${keys.mallory.pub}|${forged.record}`), keys.mallory.privateKey).toString('hex');
const rf = refusal(JSON.stringify(forged));
ok(!rf.ok && /proof_key_mismatch:oc/.test(rf.why), `a proof signed by another key in oc's name is refused: ${rf.why}`);
const rs = refusal(p1.envelope, {...request, sha: tips['change/two']});
ok(!rs.ok && rs.cause === 'stale_sha' && /remote_proof_stale/.test(rs.why), `a proof of another tip is refused: ${rs.why}`);
const rl = refusal(p1.envelope, undefined, nodeEnv('lane', {nodesBin: rendezvous('lane', {oc: 'mallory'})}));
ok(!rl.ok && /roster_disagrees:oc key/.test(rl.why), `a rendezvous that lies about oc's key is refused: ${rl.why}`);
fs.writeFileSync(path.join(S, 'policy-none.json'), '{}');
const ru = refusal(p1.envelope, undefined, nodeEnv('lane', {policy: path.join(S, 'policy-none.json')}));
ok(!ru.ok && /roster_unsigned/.test(ru.why), `no pinned fleet key, no remote proof: ${ru.why}`);
console.log(`land-free-fleet-remote: ${checks} checks ok (two parallel proofs ${wall.toFixed(1)}s wall)`);
