#!/usr/bin/env node
// engine-select-replay: replay landings through the OLD row selector and the ENGINE's, against the rows that
// really went red. Read-only: it materialises detached worktrees in a scratch directory and removes them.
//
// WHY (factory-steps-1-3 item B). WA_ENGINE_SELECTS=1 may only be flipped on when the engine's selection contains
// every row that went red on main or in a proof - measured on records, not argued. This is that measurement:
//
//   node scripts/engine-select-replay.mjs [--count 30] [--repo DIR] [--engine BIN] [--map FILE] [--json FILE]
//
// For each of the newest --count first-parent merges M on origin/main (P = M^1 the base, T = M^2 the branch tip):
//   paths   git diff P..M
//   old     scripts/required-rows.sh P, run inside a detached worktree at M (that commit's own rules)
//   engine  wa-engine plan --base <P> --tree <M> -> CORE (M's scripts/lib/fast-rows.sh) + each planned module's
//           checks from --map (default: M's own factory/module-map.json); a planned module with no checks field is
//           the whole suite, named
//   red     FAIL lines of health's section for M (<git dir>/wa-factory/health.log) and of the proof logs of T
//           (~/.wasm-agent/factory/prove-<T12>.log, <git dir>/wa-landing-queue/prove-change-*-<T12>.log)
// A row is compared by its bare name: scripts/test-foo-bar.mjs, `lua scripts/test-foo-bar.lua` and the check name
// foo-bar are one row. A red name neither selection can place is reported as unplaced, never dropped.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {execFileSync, spawnSync} from 'node:child_process';

const args = process.argv.slice(2);
const opt = (name, fallback) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : fallback; };
const REPO = path.resolve(opt('--repo', process.cwd()));
const COUNT = Number(opt('--count', '30'));
// --since REV: the first-parent merges after REV (the advisory window before the engine flip), instead of --count.
const SINCE = opt('--since', '');
const MAP = opt('--map', '');
const JSON_OUT = opt('--json', '');
const git = (...a) => execFileSync('git', ['-C', REPO, ...a], {encoding: 'utf8', maxBuffer: 1 << 28}).trim();
const gitDir = git('rev-parse', '--path-format=absolute', '--git-common-dir');

function newestEngine() {
  const explicit = opt('--engine', '');
  if (explicit) return explicit;
  const root = path.join(os.homedir(), '.wasm-agent', 'build', 'target');
  let best = null;
  for (const dir of fs.existsSync(root) ? fs.readdirSync(root) : []) {
    const bin = path.join(root, dir, 'release', 'wa-engine');
    try { const st = fs.statSync(bin); if (!best || st.mtimeMs > best.t) best = {bin, t: st.mtimeMs}; } catch {}
  }
  return best && best.bin;
}
const ENGINE = newestEngine();
const HERE = path.dirname(new URL(import.meta.url).pathname);
const BASE_OF = (m) => git('rev-parse', `${m}^1`).trim();
// The record steps of scripts/required-rows.sh, through the owner's functions ($0 = lib dir, $1 = selected file).
const WIDEN = [
  'set -u -o pipefail; lib=$0; sel=$1; shift',
  '. "$lib/fast-rows.sh"; . "$lib/recorded-readers.sh"',
  'a=$(wa_recorded_always) || exit 4; printf "%s\\n" "$a" | cut -f1',
  'w=$(wa_recorded_widen "$sel" "$@") || exit 4; printf "%s\\n" "$w" | grep "^add" | cut -f2 || true',
  'u=$(wa_recorded_unknown_paths "$@") || exit 4',
  'if [ -n "$u" ]; then g=$(wa_recorded_rows_with_changed_inputs) || exit 4; printf "%s\\n" "$g" | cut -f1; fi',
].join('\n');
if (!ENGINE) { console.error('engine-select-replay: no wa-engine binary (pass --engine)'); process.exit(2); }

const bare = (name) => {
  let s = String(name).trim().replace(/^lua\s+/, '');
  s = path.basename(s);
  s = s.replace(/^test-/, '').replace(/\.(lua|mjs|cjs|js|sh|py)$/, '');
  return s;
};

function healthReds(sha12) {
  const file = path.join(gitDir, 'wa-factory', 'health.log');
  if (!fs.existsSync(file)) return [];
  const lines = fs.readFileSync(file, 'utf8').split('\n');
  const out = new Set();
  let inside = false;
  for (const line of lines) {
    const m = line.match(/factory-health: measuring ([0-9a-f]{12})/);
    if (m) { inside = m[1] === sha12; continue; }
    if (!inside) continue;
    const f = line.match(/^FAIL (.+?) \(exit/);
    if (f) out.add(bare(f[1]));
  }
  return [...out];
}
function proofReds(tip12) {
  const files = [];
  const a = path.join(os.homedir(), '.wasm-agent', 'factory', `prove-${tip12}.log`);
  if (fs.existsSync(a)) files.push(a);
  const qdir = path.join(gitDir, 'wa-landing-queue');
  if (fs.existsSync(qdir)) for (const f of fs.readdirSync(qdir)) if (f.startsWith('prove-change-') && f.endsWith(`-${tip12}.log`)) files.push(path.join(qdir, f));
  const out = new Set();
  for (const file of files) for (const line of fs.readFileSync(file, 'utf8').split('\n')) {
    const f = line.match(/^FAIL (.+?) \(exit/);
    if (f) out.add(bare(f[1]));
  }
  return {reds: [...out], logs: files.length};
}

const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-replay-'));
function worktree(name, rev) {
  const dir = path.join(scratch, name);
  execFileSync('git', ['-C', REPO, 'worktree', 'add', '-q', '--detach', dir, rev], {stdio: 'ignore'});
  return dir;
}
function drop(dir) { spawnSync('git', ['-C', REPO, 'worktree', 'remove', '--force', dir], {stdio: 'ignore'}); }

const merges = (SINCE
  ? git('log', '--first-parent', '--merges', '--format=%H', `${SINCE}..origin/main`)
  : git('log', '--first-parent', '--merges', `-${COUNT}`, '--format=%H', 'origin/main')).split('\n').filter(Boolean);
const results = [];
try {
  for (const M of merges) {
    const P = git('rev-parse', `${M}^1`);
    let T = '';
    try { T = git('rev-parse', `${M}^2`); } catch {}
    const subject = git('log', '-1', '--format=%s', M).slice(0, 70);
    const paths = git('diff', '--name-only', P, M).split('\n').filter(Boolean);
    const tree = worktree('tree', M);
    const base = worktree('base', P);
    // old selector, in M's own tree
    const old = spawnSync('bash', ['scripts/required-rows.sh', P], {cwd: tree, encoding: 'utf8', timeout: 300000});
    const oldRows = (old.stdout || '').split('\n').filter((l) => l && !l.startsWith('#'));
    const oldWhole = old.status === 3 || oldRows.includes('*');
    // engine
    let engine = {whole: false, why: '', rows: [], planned: []};
    // --map plans with the candidate map too, so the planned module ids are the candidate's (a split map's modules).
    const planMap = MAP ? path.resolve(MAP) : path.join(tree, 'factory/module-map.json');
    const plan = spawnSync(ENGINE, ['plan', '--base', base, '--tree', tree, '--map', planMap, '--toolchain', 'node-default', '--json'], {encoding: 'utf8', timeout: 300000});
    if (plan.status !== 0) {
      engine = {whole: true, why: 'the engine answered no plan: ' + (plan.stderr || '').split('\n').slice(-2).join(' ').slice(0, 160), rows: [], planned: []};
    } else {
      const p = JSON.parse(plan.stdout);
      const mapFile = MAP ? path.resolve(MAP) : path.join(tree, 'factory/module-map.json');
      const byId = new Map(JSON.parse(fs.readFileSync(mapFile, 'utf8')).modules.map((m) => [m.id, m]));
      engine.planned = (p.prove || []).map((e) => e.id);
      const gaps = engine.planned.filter((id) => !byId.get(id) || !Array.isArray(byId.get(id).checks));
      if (gaps.length) {
        engine.whole = true; engine.why = 'no checks field: ' + gaps.join(', ');
      } else {
        const core = spawnSync('bash', ['-c', '. scripts/lib/fast-rows.sh 2>/dev/null; wa_fast_core_checks 2>/dev/null'], {cwd: tree, encoding: 'utf8'});
        const rows = new Set((core.stdout || '').split('\n').filter(Boolean));
        for (const id of engine.planned) for (const c of byId.get(id).checks) rows.add(c);
        engine.rows = [...rows];
        // WHAT required-rows.sh DOES AFTER THE ENGINE, so the replay judges the real selection: (1) the whole-node rows
        // are filtered by what their node loads (scripts/lib/whole-node-rows.sh), (2) the record widens - every Lua row
        // whose recorded input or listed directory is a changed path, and every Lua row the record has no line for.
        const filt = spawnSync('bash', ['-c', '. "$0" && wa_whole_node_filter /dev/stdin "$1" "${@:2}"', path.join(HERE, 'lib', 'whole-node-rows.sh'), P, ...paths],
          {cwd: REPO, encoding: 'utf8', input: engine.rows.join('\n') + '\n',
           env: {...process.env, WA_WHOLE_NODE_ROWS: path.join(HERE, '..', 'factory', 'whole-node-rows.txt'), WA_LOADED_DIR: path.join(gitDir, 'wa-factory', 'loaded')}});
        if (filt.status === 0) { engine.dropped = engine.rows.length - filt.stdout.split('\n').filter(Boolean).length; engine.rows = filt.stdout.split('\n').filter(Boolean); }
        // The widening is the OWNER's (scripts/lib/recorded-readers.sh), never a copy here: run in this landing's tree
        // (its row inventory and fast-path.exclude) with this tree's record and library - the rows that read
        // everything, the recorded readers of the changed paths, and the rows whose inputs moved when a path is unknown.
        const sel = path.join(os.tmpdir(), `wa-replay-sel-${process.pid}`);
        fs.writeFileSync(sel, engine.rows.join('\n') + '\n');
        // THE RECORD AS OF THE LANDING'S BASE, from the ledger (scripts/records-from-ledger.mjs --rev): a record measured
        // on a later tree is unusable on an older one, so replaying with today's record would select everything.
        const rec = path.join(os.tmpdir(), `wa-replay-rec-${process.pid}.tsv`);
        const gen = spawnSync('node', [path.join(HERE, 'records-from-ledger.mjs'), '--rev', BASE_OF(M), '--out', rec], {cwd: REPO, encoding: 'utf8', timeout: 600000});
        const wid = gen.status === 0
          ? spawnSync('bash', ['-c', WIDEN, path.join(HERE, 'lib'), sel, ...paths], {cwd: tree, encoding: 'utf8', env: {...process.env, WA_RECORDED_ROWS: rec}})
          : {status: 4, stderr: `record generation failed: ${(gen.stderr || '').trim().slice(0, 120)}`};
        fs.rmSync(rec, {force: true});
        fs.rmSync(sel, {force: true});
        const widened = new Set(engine.rows);
        if (wid.status === 0) for (const r of wid.stdout.split('\n').filter(Boolean)) widened.add(r);
        else { engine.whole = true; engine.why = `record widening failed: ${(wid.stderr || '').trim().slice(0, 120)}`; }
        engine.widened = widened.size - engine.rows.length;
        engine.rows = [...widened];
      }
    }
    drop(tree); drop(base);
    const proof = T ? proofReds(T.slice(0, 12)) : {reds: [], logs: 0};
    const reds = [...new Set([...healthReds(M.slice(0, 12)), ...proof.reds])];
    const oldSet = new Set(oldRows.map(bare));
    const engSet = new Set(engine.rows.map(bare));
    const oldMissed = oldWhole ? [] : reds.filter((r) => !oldSet.has(r));
    const engMissed = engine.whole ? [] : reds.filter((r) => !engSet.has(r));
    results.push({merge: M.slice(0, 12), tip: T.slice(0, 12), subject, paths: paths.length,
      old: oldWhole ? '*' : oldRows.length, engine: engine.whole ? '*' : engine.rows.length, engine_why: engine.why,
      planned: engine.planned, reds, proof_logs: proof.logs, old_missed: oldMissed, engine_missed: engMissed, dropped: engine.dropped || 0, widened: engine.widened || 0,
      // AGREE (the flip's count, Victor 09/12): the engine narrowed and missed no red row. A whole-suite answer is safe but proves nothing.
      agree: !engine.whole && engMissed.length === 0});
    const r = results[results.length - 1];
    console.log(`${r.merge} paths=${String(r.paths).padStart(3)} old=${String(r.old).padStart(4)} engine=${String(r.engine).padStart(4)} reds=${r.reds.length} missed(old/eng)=${r.old_missed.length}/${r.engine_missed.length} ${r.subject}${r.engine_why ? '  [' + r.engine_why + ']' : ''}${r.engine_missed.length ? '  ENGINE MISSED: ' + r.engine_missed.join(',') : ''}${r.dropped ? '  whole-node dropped ' + r.dropped : ''}`);
  }
} finally {
  fs.rmSync(scratch, {recursive: true, force: true});
  spawnSync('git', ['-C', REPO, 'worktree', 'prune'], {stdio: 'ignore'});
}
const nums = (k) => results.map((r) => r[k]).filter((v) => typeof v === 'number').sort((a, b) => a - b);
const median = (a) => a.length ? a[Math.floor((a.length - 1) / 2)] : null;
const summary = {landings: results.length,
  old_whole: results.filter((r) => r.old === '*').length, engine_whole: results.filter((r) => r.engine === '*').length,
  old_median_rows: median(nums('old')), engine_median_rows: median(nums('engine')),
  landings_with_reds: results.filter((r) => r.reds.length).length,
  agreeing: results.filter((r) => r.agree).length,
  engine_missed_landings: results.filter((r) => r.engine_missed.length).length,
  old_missed_landings: results.filter((r) => r.old_missed.length).length};
console.log('summary ' + JSON.stringify(summary));
if (JSON_OUT) fs.writeFileSync(JSON_OUT, JSON.stringify({summary, results}, null, 2));
