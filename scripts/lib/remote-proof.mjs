// OTHER NODES PROVE (land-free-fleet item 3, Victor 15/12): one lane writes main, every node with the toolchain proves.
//
// The prototype (scripts/fleet-lane.mjs, fleet-prove.mjs) trusted any verdict that reached its board. This is the
// trusted half of that direction, for one peer at a time:
//
//   1. proveOnNode - a node proves the EXACT tip of a branch in its own checkout and writes a proof record, signed with
//      its node key (`wa vault fleet sign-proof`: wa-proof-v1, rust/wa-vault/src/fleet_proof.rs). A node without the
//      toolchain the proof needs refuses BY NAME (toolchain_missing:cargo on work) instead of proving it red.
//   2. admitRemoteProof - the lane, on the node that writes main, admits a request only on a proof whose signature
//      verifies against the key the FLEET-KEY-SIGNED mesh roster carries for its node, and only when that node is a
//      master there (`wa vault fleet verify-proof`: Roster::read_signed, never the unsigned rendezvous /nodes), and
//      only for the exact tip, base and plan the request names, green.
//   3. casLand - the lane merges and moves main by COMPARE-AND-SWAP: `git push --force-with-lease=refs/heads/main:<the
//      main it merged on>`. Two landings that race cannot lose one another: the loser is told main moved, re-merges on
//      the new main and swaps again (bounded), and a merge conflict is a refusal, never a forced push.
//
// Every effect is a named result ({ok, why}); nothing here asks an operator for anything.
import {createHash} from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawn, spawnSync} from 'node:child_process';

export const REMOTE_PROOF_KIND = 'wa-remote-proof';
export const CAS_ATTEMPTS = 5;

const sh = (cmd, args, opts = {}) => spawnSync(cmd, args, {encoding: 'utf8', maxBuffer: 1 << 26, ...opts});
const gitIn = (dir, env = {}) => (...args) => sh('git', ['-C', dir, ...args], {env: {...process.env, ...env}});
const IDENT = {GIT_AUTHOR_NAME: 'wa fleet lane', GIT_AUTHOR_EMAIL: 'lane@wa.invalid', GIT_COMMITTER_NAME: 'wa fleet lane', GIT_COMMITTER_EMAIL: 'lane@wa.invalid'};

/// The wa binary that answers `vault fleet ...`: the one named, else the node's own `wa`.
export function vaultBin(explicit = '') {
  return explicit || process.env.WA_VAULT_BIN || process.env.WA_BIN || 'wa';
}

/// Which of `needs` this node lacks, by `command -v` in its own PATH: [] when it has them all.
export function missingToolchain(needs = ['cargo'], env = process.env) {
  return needs.filter((tool) => sh('bash', ['-c', `command -v ${tool}`], {env}).status !== 0);
}

function runCommand(command, {cwd, env}) {
  return new Promise((resolve) => {
    const child = spawn('bash', ['-c', command], {cwd, env, stdio: ['ignore', 'pipe', 'pipe']});
    let out = '';
    child.stdout.on('data', (d) => { out += d; });
    child.stderr.on('data', (d) => { out += d; });
    child.on('close', (code) => resolve({code: code ?? 1, out}));
    child.on('error', (error) => resolve({code: 1, out: String(error.message)}));
  });
}

const exactBase = (value) => typeof value === 'string' && /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/.test(value);
const exactPlan = (value) => typeof value === 'string' && /^[0-9a-f]{64}$/.test(value);

/// Identity of the exact command and ordered tool requirements. The lane derives this from its own plan.
export function proofPlanId(cmd, needs = ['cargo']) {
  return createHash('sha256').update(JSON.stringify(['wa-remote-proof-plan-v1', cmd, needs])).digest('hex');
}

/// Prove `tip` of `branch` on this node with origin/main pinned to `base`: {ok, refused?, why, record, envelope}. `node` is this node's name (it must be
/// the roster's own name for the signature to verify), `tree` its own checkout (cloned from `origin` when absent),
/// `cmd` the proof command (exit 0 is green), `needs` the tools the proof needs on PATH, `env` this node's environment
/// (its node key, policy, roster and rendezvous - what `wa vault fleet sign-proof` reads), `bin` the wa that signs.
export async function proveOnNode({node, tree, origin, branch, tip, base, cmd, needs = ['cargo'], env = process.env, bin = ''} = {}) {
  const missing = missingToolchain(needs, env);
  if (missing.length) {
    return {ok: false, refused: 'toolchain_missing', why: `toolchain_missing:${missing.join(',')} on ${node} (this proof needs ${needs.join(', ')}); nothing was proved`};
  }
  if (!fs.existsSync(path.join(tree, '.git'))) {
    const c = sh('git', ['clone', '-q', '--no-checkout', origin, tree]);
    if (c.status !== 0) return {ok: false, refused: 'checkout_failed', why: `checkout_failed: ${c.stderr.trim()}`};
  }
  const git = gitIn(tree);
  const f = git('fetch', '-q', 'origin', `+refs/heads/${branch}:refs/remotes/origin/${branch}`, '+refs/heads/main:refs/remotes/origin/main');
  if (f.status !== 0) return {ok: false, refused: 'fetch_failed', why: `fetch_failed: ${f.stderr.trim()}`};
  const fetched = git('rev-parse', `refs/remotes/origin/${branch}`).stdout.trim();
  if (fetched !== tip) return {ok: false, refused: 'tip_moved', why: `tip_moved: ${branch} is ${fetched.slice(0, 12)} on origin, the request is ${String(tip).slice(0, 12)}`};
  if (!exactBase(base)) return {ok: false, refused: 'base_identity_missing', why: 'base_identity_missing: request needs a full base commit ID'};
  const fetchedBase = git('rev-parse', 'refs/remotes/origin/main').stdout.trim();
  if (fetchedBase !== base) return {ok: false, refused: 'base_moved', why: `base_moved: origin/main is ${fetchedBase}, the request is ${base}`};
  if (typeof cmd !== 'string' || !cmd.trim()) return {ok: false, refused: 'plan_identity_missing', why: 'plan_identity_missing: proof needs a nonempty command'};
  const plan = proofPlanId(cmd, needs);
  const co = git('checkout', '-q', '--force', '--detach', tip);
  if (co.status !== 0) return {ok: false, refused: 'checkout_failed', why: `checkout_failed: ${co.stderr.trim()}`};
  const head = git('rev-parse', 'HEAD').stdout.trim();
  const treeHash = git('rev-parse', 'HEAD^{tree}').stdout.trim();
  const startedAt = Date.now();
  const run = await runCommand(cmd, {cwd: tree, env});
  const endedAt = Date.now();
  const record = {
    kind: REMOTE_PROOF_KIND, v: 1, node, branch, tip: head, tree: treeHash, base, plan,
    verdict: run.code === 0 ? 'green' : 'red', exit: run.code,
    started_at: Math.floor(startedAt / 1000), ended_at: Math.floor(endedAt / 1000), seconds: Math.round((endedAt - startedAt) / 1000),
    cores: os.cpus().length, toolchain: needs, tail: run.out.trim().split('\n').slice(-3).join('\n').slice(0, 400),
  };
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-remote-proof-'));
  try {
    const file = path.join(scratch, 'record.json');
    fs.writeFileSync(file, JSON.stringify(record));
    const signed = sh(vaultBin(bin), ['vault', 'fleet', 'sign-proof', '--from', file], {env});
    if (signed.status !== 0) return {ok: false, refused: 'sign_failed', why: `sign_failed: ${(signed.stderr || signed.stdout).trim()}`, record};
    return {ok: record.verdict === 'green', why: record.verdict, record, envelope: signed.stdout.trim()};
  } finally {
    fs.rmSync(scratch, {recursive: true, force: true});
  }
}

/// The lane's admission of a request on a remote proof: {ok, cause, why, record}. `bin` defaults to the wa that
/// checks the signature against the signed mesh roster in `env`; the request is {branch, sha, base, plan}.
export function admitRemoteProof({envelope, request = {}, env = process.env, bin = ''} = {}) {
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-remote-admit-'));
  try {
    const file = path.join(scratch, 'proof.json');
    fs.writeFileSync(file, String(envelope || ''));
    const v = sh(vaultBin(bin), ['vault', 'fleet', 'verify-proof', file], {env});
    if (v.status !== 0) return {ok: false, cause: 'policy_refused', why: `remote_proof_unverified: ${(v.stderr || v.stdout).trim().split('\n').pop()}`};
    let record;
    try { record = JSON.parse(v.stdout.trim().split('\n').pop()); } catch { return {ok: false, cause: 'policy_refused', why: 'remote_proof_unverified: the verified record is not json'}; }
    if (record.kind !== REMOTE_PROOF_KIND) return {ok: false, cause: 'policy_refused', why: `remote_proof_kind: ${record.kind}`, record};
    if (typeof request?.branch !== 'string' || !request.branch || !exactBase(request.sha) || record.branch !== request.branch || record.tip !== request.sha) {
      return {ok: false, cause: 'stale_sha', why: `remote_proof_stale: the proof is of ${record.branch}@${String(record.tip).slice(0, 12)}, the request is ${request?.branch}@${String(request?.sha).slice(0, 12)}`, record};
    }
    if (record.verdict !== 'green') return {ok: false, cause: 'own_rows_red', why: `remote_proof_red: ${record.node} proved it ${record.verdict}`, record};
    if (!exactBase(request.base) || !exactBase(record.base)) {
      return {ok: false, cause: 'policy_refused', why: 'remote_proof_base_identity_missing: request and signed record need full base commit IDs', record};
    }
    if (record.base !== request.base) {
      return {ok: false, cause: 'stale_sha', why: `remote_proof_base_mismatch: the proof base is ${record.base}, the request is ${request.base}`, record};
    }
    if (!exactPlan(request.plan) || !exactPlan(record.plan)) {
      return {ok: false, cause: 'policy_refused', why: 'remote_proof_plan_identity_missing: request and signed record need proof plan IDs', record};
    }
    if (record.plan !== request.plan) {
      return {ok: false, cause: 'policy_refused', why: `remote_proof_plan_mismatch: the proof plan is ${record.plan}, the request is ${request.plan}`, record};
    }
    return {ok: true, cause: null, why: `admitted on ${record.node}'s signed proof of ${String(record.tip).slice(0, 12)} (${record.seconds}s)`, record};
  } finally {
    fs.rmSync(scratch, {recursive: true, force: true});
  }
}

/// Land `branch`@`tip` from the lane clone `repo` onto `remote`'s main by compare-and-swap: {ok, main, attempts, why}.
/// Each attempt merges on the main it just read and pushes only if main is still that sha; a lost race re-reads main.
export function casLand({repo, remote = 'origin', branch, tip, attempts = CAS_ATTEMPTS, onAttempt = () => {}} = {}) {
  const git = gitIn(repo, IDENT);
  const tries = [];
  for (let i = 1; i <= attempts; i += 1) {
    const f = git('fetch', '-q', remote, '+refs/heads/main:refs/remotes/' + remote + '/main');
    if (f.status !== 0) return {ok: false, attempts: i, why: `remote_unreachable: ${f.stderr.trim()}`, tries};
    const expected = git('rev-parse', `refs/remotes/${remote}/main`).stdout.trim();
    if (git('merge-base', '--is-ancestor', tip, expected).status === 0) return {ok: true, main: expected, attempts: i, why: 'already on main', tries};
    git('checkout', '-q', '--force', '--detach', expected);
    const subject = git('log', '-1', '--format=%s', tip).stdout.trim();
    const m = git('-c', 'rerere.enabled=false', 'merge', '--no-ff', '-q', '-m', `merge(${branch}): ${subject}`, tip);
    if (m.status !== 0) {
      git('merge', '--abort');
      return {ok: false, attempts: i, why: `conflict: ${branch} does not merge onto ${expected.slice(0, 12)}`, tries};
    }
    const merged = git('rev-parse', 'HEAD').stdout.trim();
    onAttempt({attempt: i, expected, merged});
    const p = git('push', '-q', `--force-with-lease=refs/heads/main:${expected}`, remote, `${merged}:refs/heads/main`);
    tries.push({attempt: i, expected, merged, pushed: p.status === 0});
    if (p.status === 0) return {ok: true, main: merged, attempts: i, why: `main ${expected.slice(0, 12)} -> ${merged.slice(0, 12)}`, tries};
    // A refused swap is main having moved: read it again and re-merge. Anything else is not retried.
    if (!/stale info|rejected|fetch first|non-fast-forward/.test(p.stderr)) return {ok: false, attempts: i, why: `push_failed: ${p.stderr.trim()}`, tries};
  }
  return {ok: false, attempts, why: `main_kept_moving: ${attempts} swaps lost`, tries};
}
