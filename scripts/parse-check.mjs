#!/usr/bin/env node
// A FILE THAT DOES NOT PARSE IS NOT PROVEN (mission prove-request-parses-first, Fable 02/12 16:10Z).
//
// MEASURED: a "\n" escape that had become a real newline in lua/core/services_cli.lua:282 reached a 15-minute proof,
// and nothing between that commit and the proof had parsed one file of the branch (stack-2, 16:05Z). The proof is the
// most expensive step a worker has, and it spent itself on a tree whose own code could not load.
//
// ONE OWNER, ONE LIST OF PARSERS - this file. The place a worker asks for its proof (scripts/landing-queue.mjs
// `prove`, the command `scripts/mission.sh prove` calls) asks parseChanged() before it takes a prove slot, before it
// merges origin/main and before any ship check runs. Any other caller asks the same function, so no second list of
// parsers can drift from this one.
//
// WHAT IS JUDGED: every ADDED or MODIFIED file of <base>...<ref> (git diff --name-only --diff-filter=AM), READ FROM
// THE COMMIT (git show <ref>:<file>) and never from a worktree, written into a scratch directory and handed to the
// parser the tree itself trusts for that language:
//   .lua            luac -p, Lua 5.4. The host vendors Lua 5.4 (rust/wa-host-support/vendor/lua is 5.4.8), so a file
//                   5.4 cannot load is a file the program cannot run. A 5.5 luac is NOT used: this node's
//                   /usr/bin/luac is 5.5.1, and judging a branch against a grammar the tree does not run is a false
//                   answer in both directions.
//   .sh             bash -n
//   .mjs .cjs .js   node --check
//   .json           JSON.parse - the reader the queue and the tree use - and the line is the one V8 names.
// Any other extension is not judged: a parser is a claim about a language, and this file makes only claims it checks.
//
// The cost is seconds and no row: this tree's own 2420 such files parse in ~4 s twelve at a time, and a branch changes
// tens of files.
//
// CLI (an operator's own question, not a gate of its own):
//   node scripts/parse-check.mjs --ref <branch> [--base origin/main] [--repo <dir>] [--json]
// Exit: 0 every changed file parses; 1 does_not_parse (one "does_not_parse: <file>:<line>" line per failure);
//       75 no parser on this node for a language the branch changed (nothing was judged, so nothing is green);
//       76 the base did not resolve (nothing was judged).
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';

const TIMEOUT_MS = 120000;
const MAX_BUFFER = 64 << 20;
const elapsed = started => Math.round((Date.now() - started) / 100) / 10;

// ---- the parsers, as facts about this node ---------------------------------------------------
// A parser that is not on PATH is not a parser: never a silent pass, and never a guess about what a shell would find.
export function onPath(name) {
  const exts = process.platform === 'win32' ? ['', '.exe', '.cmd', '.bat'] : [''];
  for (const dir of String(process.env.PATH || '').split(path.delimiter)) {
    if (!dir) continue;
    for (const ext of exts) {
      const candidate = path.join(dir, name + ext);
      try {
        if (!fs.statSync(candidate).isFile()) continue;
        fs.accessSync(candidate, fs.constants.X_OK);
        return candidate;
      } catch {}
    }
  }
  return null;
}

function run(bin, argv, extra = {}) {
  const r = spawnSync(bin, argv, {encoding: 'utf8', timeout: TIMEOUT_MS, maxBuffer: MAX_BUFFER, ...extra});
  const out = String(r.stdout || '') + String(r.stderr || '');
  if (r.error) return {code: r.error.code === 'ENOENT' ? -1 : 124, out: out + ' ' + r.error.message};
  return {code: r.status === null ? 124 : r.status, out};
}

// THE LUA PARSER THIS TREE TRUSTS IS LUA 5.4 (header): every candidate is asked which version it is, so a 5.5 on PATH
// can never judge a 5.4 tree. luac -p compiles and discards, which is exactly the question.
let luaCache;
export function luaParser() {
  if (luaCache !== undefined) return luaCache;
  luaCache = null;
  for (const name of ['luac5.4', 'lua5.4', 'luac', 'lua']) {
    const bin = onPath(name);
    if (!bin) continue;
    const version = run(bin, ['-v']).out;
    const m = /Lua (\d+)\.(\d+)(?:\.(\d+))?/.exec(version);
    if (!m || m[1] !== '5' || m[2] !== '4') continue;
    const said = `Lua ${m[1]}.${m[2]}${m[3] ? '.' + m[3] : ''}`;
    luaCache = name.startsWith('luac')
      ? {bin, parser: `${name} -p / ${said}`, argv: file => ['-p', file]}
      : {bin, parser: `${name} loadfile / ${said}`, argv: () => ['-e', 'assert(loadfile(os.getenv("WA_PARSE_CHECK_FILE")))'], env: file => ({WA_PARSE_CHECK_FILE: file})};
    return luaCache;
  }
  return luaCache;
}

// ---- the line a parser names, and its own words -----------------------------------------------
const lineOf = (out, patterns, fallback = 1) => {
  for (const p of patterns) { const m = p.exec(out); if (m) return Number(m[1]); }
  return fallback;
};

// What a reader needs, without this node's scratch path and without stack frames.
function detailOf(out, dir, rel) {
  const kept = String(out || '').split(/\r?\n/)
    .map(line => line.split(dir + path.sep).join('').split(dir).join('').trim())
    .filter(line => line && !/^Node\.js v/.test(line) && !/^at /.test(line) && !/^\^+$/.test(line));
  // AN ERROR IS THE WORDS OF THE ERROR, not the last line of a multi-line one: JSON.parse's message spans lines and
  // ends with " is not valid JSON, which says nothing on its own.
  let text = kept.find(line => /^[A-Za-z]*Error: /.test(line)) || (kept.length ? kept[kept.length - 1] : '');
  // LUA SHORTENS A LONG CHUNK NAME ITSELF (luaO_chunkid: "..." plus the tail, past LUA_IDSIZE), so a scratch path is
  // not always a prefix this can strip. Cutting at the file's own path handles both shapes, and it is the only part of
  // the line a reader needs.
  const at = rel ? text.indexOf(rel) : -1;
  if (at > 0) text = text.slice(at);
  return text
    .replace(/^(?:\S*\/)?(?:luac|lua|bash|node|sh)[\w.]*: /, '')
    .replace(new RegExp(`^${rel.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}:\\s*(?:line\\s+)?[0-9]+: `), '')
    .slice(0, 300);
}

// ---- one verdict per file --------------------------------------------------------------------
const JUDGED = ['.lua', '.sh', '.mjs', '.cjs', '.js', '.json'];
const extOf = rel => {
  const ext = path.extname(rel).toLowerCase();
  return JUDGED.includes(ext) ? ext : null;
};

// {parser, ok, line, detail} - or {unavailable: <language>} when this node has no parser for it.
function judge(rel, local, dir) {
  const ext = extOf(rel);
  if (ext === '.lua') {
    const lua = luaParser();
    if (!lua) return {unavailable: 'Lua 5.4 (no luac 5.4 on PATH)'};
    const r = run(lua.bin, lua.argv(local), lua.env ? {env: {...process.env, ...lua.env(local)}} : {});
    return {parser: lua.parser, ok: r.code === 0, line: lineOf(r.out, [/:([0-9]+):/], 1), detail: detailOf(r.out, dir, rel)};
  }
  if (ext === '.sh') {
    const r = run('bash', ['-n', local]);
    return {parser: 'bash -n', ok: r.code === 0, line: lineOf(r.out, [/line ([0-9]+):/], 1), detail: detailOf(r.out, dir, rel)};
  }
  if (ext === '.json') {
    const r = run(process.execPath, ['-e', 'JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"))', local]);
    return {parser: 'JSON.parse', ok: r.code === 0, line: lineOf(r.out, [/<anonymous_script>:([0-9]+)/, /\(line ([0-9]+) column [0-9]+\)/], 1), detail: detailOf(r.out, dir, rel)};
  }
  const r = run(process.execPath, ['--check', local]);
  return {parser: 'node --check', ok: r.code === 0, line: lineOf(r.out, [/^[^\n]*?:([0-9]+)\s*$/m], 1), detail: detailOf(r.out, dir, rel)};
}

// ---- the changed set, read from the commit ----------------------------------------------------
// -z, so a path with a space or a quote is one path and not a git-quoted string.
//
// --no-renames IS NOT DECORATION (amendment 02/12 16:24Z): with rename detection on - git's default - a file that is
// RENAMED AND EDITED is reported as R, and R is not in --diff-filter=AM, so the new path was never parsed and a broken
// line moved into a new name could still reach a proof. With renames off the same change is a delete of the old path
// and an ADD of the new one, which is what it is for this question.
//
// null when the base does not resolve.
export function changedFiles(repo, base, ref) {
  const r = spawnSync('git', ['-C', repo, 'diff', '--name-only', '-z', '--no-renames', '--diff-filter=AM', `${base}...${ref}`], {encoding: 'utf8', maxBuffer: MAX_BUFFER});
  if (r.status !== 0) return null;
  return String(r.stdout || '').split('\0').filter(Boolean);
}

// The symlinks of a tree, read once: a mode of 120000 is a link, and its blob is the path it points at.
function symlinkPaths(repo, ref) {
  const links = new Set();
  const r = spawnSync('git', ['-C', repo, 'ls-tree', '-r', '-z', '--full-tree', ref], {encoding: 'utf8', maxBuffer: MAX_BUFFER});
  if (r.status !== 0) return links;
  for (const entry of String(r.stdout || '').split('\0')) {
    const tab = entry.indexOf('\t');
    if (tab < 0) continue;
    if (entry.slice(0, tab).split(' ')[0] === '120000') links.add(entry.slice(tab + 1));
  }
  return links;
}

// ---- the one way a file is not judged: a fixture that MUST NOT parse ---------------------------------------------
// A test may genuinely need a file its own language rejects - an invalid .json a reader must refuse, a .lua with a
// broken line a repair path must find. A branch that touches such a file would otherwise be refused for ever, so it is
// listed HERE, once, by name, with the reason it is not source; parseChanged() skips it by name and says so in its
// answer, and the refusal names this list as the way out. There is NO env switch and NO pattern: one name per line, so
// a reader sees every hole there is.
//
// MEASURED 02/12 (amendment 16:24Z, mission prove-request-parses-first): this tree has none. Every one of its 2420
// tracked .lua/.sh/.mjs/.cjs/.js/.json files parses with the parsers above (whole-tree scan, 3.9 s, 0 failures), so the
// list is empty - and it stays empty until a branch shows a file that HAS to be here. Never add a line to make a red
// prove green: a listed file is not judged again.
export const NOT_SOURCE = new Map([
]);

// THE WHOLE ANSWER: {ok, base_unknown, failures, unavailable, checked, parsers, skipped, seconds}.
// `files` lets a caller (a test) hand in a set it already knows; every real caller names a repo, a base and a ref.
// `notSource` is the exemption list (NOT_SOURCE by default) - injectable, so the row that guards the mechanism does not
// have to ship a hole in the real list to test one.
export function parseChanged({repo = process.cwd(), base = 'origin/main', ref, files = null, notSource = NOT_SOURCE} = {}) {
  const started = Date.now();
  const result = {ok: true, base_unknown: false, failures: [], unavailable: [], checked: [], parsers: [], skipped: [], seconds: 0};
  if (!ref) throw new Error('parse-check: no ref to parse (pass ref, or --ref <branch> on the command line)');
  const list = files || changedFiles(repo, base, ref);
  if (!list) {
    result.ok = false;
    result.base_unknown = true;
    result.seconds = elapsed(started);
    return result;
  }
  // A PATH IS NOT JUDGED FOR EXACTLY TWO REASONS, and both are named in the answer: it is a symlink (git keeps its blob
  // as the path it points at, so "parsing" one would judge a string), or it is a line in NOT_SOURCE (a fixture that must
  // not parse, listed by name with its reason). Nothing else is skipped, and no env switch turns this off.
  const links = symlinkPaths(repo, ref);
  const judged = [];
  for (const rel of list) {
    if (!extOf(rel)) continue;
    if (links.has(rel)) { result.skipped.push({file: rel, why: 'a symlink: git keeps its blob as the path it points at'}); continue; }
    if (notSource.has(rel)) { result.skipped.push({file: rel, why: notSource.get(rel)}); continue; }
    judged.push(rel);
  }
  if (!judged.length) {
    result.seconds = elapsed(started);
    return result;
  }
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-parse-check-'));
  try {
    for (const rel of judged) {
      const show = spawnSync('git', ['-C', repo, 'show', `${ref}:${rel}`], {maxBuffer: MAX_BUFFER});
      // A path git lists but the commit does not hold (a delete, a rename away) is not a file this branch adds.
      if (show.status !== 0) continue;
      const local = path.join(dir, ...rel.split('/'));
      fs.mkdirSync(path.dirname(local), {recursive: true});
      fs.writeFileSync(local, show.stdout);
      const verdict = judge(rel, local, dir);
      if (verdict.unavailable) {
        result.unavailable.push({file: rel, language: verdict.unavailable});
        continue;
      }
      result.checked.push({file: rel, parser: verdict.parser});
      if (!result.parsers.includes(verdict.parser)) result.parsers.push(verdict.parser);
      if (!verdict.ok) result.failures.push({file: rel, line: verdict.line, parser: verdict.parser, detail: verdict.detail});
    }
  } finally {
    fs.rmSync(dir, {recursive: true, force: true});
  }
  result.seconds = elapsed(started);
  result.ok = !result.failures.length && !result.unavailable.length;
  return result;
}

// The refusal, in the one shape the mission names: refused(does_not_parse: <file>:<line>).
export const doesNotParseLine = result => {
  const first = result && result.failures && result.failures[0];
  return first ? `refused(does_not_parse: ${first.file}:${first.line})` : null;
};

// ---- the command line --------------------------------------------------------------------------
function parseArgs(argv) {
  const options = {base: 'origin/main', repo: process.cwd(), json: false, ref: null};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--ref' || a === '--branch') options.ref = argv[++i];
    else if (a === '--base') options.base = argv[++i];
    else if (a === '--repo') options.repo = path.resolve(argv[++i]);
    else if (a === '--json') options.json = true;
    else throw new Error('parse-check: unknown argument ' + a);
  }
  return options;
}

function cli() {
  const options = parseArgs(process.argv.slice(2));
  if (!options.ref) {
    console.error('usage: node scripts/parse-check.mjs --ref <branch> [--base origin/main] [--repo <dir>] [--json]');
    process.exitCode = 75;
    return;
  }
  const result = parseChanged(options);
  if (options.json) {
    process.stdout.write(JSON.stringify(result, null, 2) + '\n');
  } else if (result.base_unknown) {
    console.error(`parse-check: base_unknown: ${options.base} does not resolve in ${options.repo}; nothing was judged`);
  } else {
    for (const f of result.failures) console.log(`does_not_parse: ${f.file}:${f.line} (${f.parser}: ${f.detail})`);
    for (const u of result.unavailable) console.log(`no_parser: ${u.file}: ${u.language} is not on this node`);
    for (const s of result.skipped) console.log(`not_judged: ${s.file} (${s.why})`);
    if (result.ok) {
      console.log(`parse-check ok: ${result.checked.length} added or modified file(s) of ${options.base}...${options.ref} parse`
        + (result.parsers.length ? ` (${result.parsers.join(', ')})` : '') + ` in ${result.seconds} s`
        + (result.skipped.length ? `; ${result.skipped.length} file(s) not judged and named above` : ''));
    }
  }
  process.exitCode = result.base_unknown ? 76 : result.failures.length ? 1 : result.unavailable.length ? 75 : 0;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) cli();
