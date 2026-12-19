// THE QUEUE'S CODE IS DERIVED, NEVER LISTED (law 22, 15/12). scripts/landing-queue.mjs re-executes a waiter from a
// SNAPSHOT of origin/main's queue code (A WAITER NEVER DECIDES WITH OLD CODE, 01/12). That snapshot was a hand list,
// and four times (02/12 proof-records.mjs, 11/12 prove-budget.mjs, 15/12 proof-forgive.mjs and node-binaries.sh) the
// queue started to import or READ a file the list did not name: the snapshot could not start (MODULE_NOT_FOUND /
// ENOENT) and a 20+ minute proof found it. The file set is now the closure of what the code itself names, followed
// from its roots:
//   - a static import / export-from / import() of a relative path,
//   - new URL('<relative>', import.meta.url),
//   - path.join|resolve(<anchor>, '<literal>', ...) and `${anchor}/<literal>`, where an anchor is the file's own
//     directory (path.dirname(fileURLToPath(import.meta.url)), import.meta.dirname) or a name bound to one
//     (const HERE = ..., const SELF_ROOT = path.resolve(HERE, '..')), including an object property handed one
//     ({scriptsRoot: SELF_ROOT}) and joined by that name in another file of the closure,
//   - in a shell file: a variable set from dirname "$0" / "${BASH_SOURCE[0]}" followed by /<literal>.
// A candidate counts only when it is a FILE of the tree being read (a directory or a missing path is not code), and
// never one outside the tree. What it does NOT follow: a path relative to the process cwd or to a checkout handed in
// at run time (canonical, the lane tree) - those run from that checkout, not from the snapshot.
// One owner: the reader decides the tree (the working files, or a commit through git), the rule is this file.
import path from 'node:path';
import fs from 'node:fs';
import {spawnSync} from 'node:child_process';

// The files the snapshot is STARTED from: the snapshot runs scripts/landing-queue.mjs and nothing else.
export const QUEUE_ROOTS = ['scripts/landing-queue.mjs'];

const DIR_EXPR = /path\.dirname\(\s*fileURLToPath\(\s*import\.meta\.url\s*\)\s*\)|import\.meta\.dirname/g;
const MARK = '__wa_file_dir__';
const ID = '[A-Za-z_$][\\w$]*';
const LIT = `'[^'\\n]*'|"[^"\\n]*"`;
const unquote = s => s.slice(1, -1);
const inside = rel => rel && rel !== '.' && !rel.startsWith('..') && !path.posix.isAbsolute(rel);
const norm = p => path.posix.normalize(p).replace(/\/$/, '');
const literals = rest => [...rest.matchAll(new RegExp(LIT, 'g'))].map(x => unquote(x[0]));

// <file, text> -> the anchors of this file: name -> repo-relative directory (or file) it stands for.
function anchorsOf(file, marked, roots) {
  const anchors = new Map([...roots, [MARK, path.posix.dirname(file)]]);
  const decl = new RegExp('(?:const|let|var)\\s+(' + ID + ')\\s*=\\s*(?:path\\.(join|resolve|dirname)\\(\\s*(' + ID
    + ')\\s*((?:,\\s*(?:' + LIT + ')\\s*)*)\\)|(' + ID + '))\\s*[;,\\n]', 'g');
  for (let grew = true; grew;) {
    grew = false;
    for (const m of marked.matchAll(decl)) {
      if (anchors.has(m[1])) continue;
      const value = m[2] ? evalJoin(anchors, m[2], m[3], m[4] || '') : (anchors.has(m[5]) ? anchors.get(m[5]) : null);
      if (value !== null) { anchors.set(m[1], value); grew = true; }
    }
  }
  return anchors;
}
function evalJoin(anchors, fn, base, rest) {
  if (!anchors.has(base)) return null;
  const parts = literals(rest);
  if (fn === 'dirname') return parts.length ? null : path.posix.dirname(anchors.get(base));
  return norm(path.posix.join(anchors.get(base), ...parts)) || '.';
}
const stripComments = text => String(text).split('\n').filter(l => !/^\s*(\/\/|\*|\/\*|#)/.test(l)).join('\n');

// <file, text, roots> -> the repo-relative paths this file's text names by one of the rules above (unchecked).
export function namedPaths(file, text, roots = new Map()) {
  const dir = path.posix.dirname(file);
  const out = new Set();
  const add = rel => { const p = norm(rel); if (inside(p)) out.add(p); };
  // A whole-line comment names nothing (a comment that quotes an import is not one).
  const body = stripComments(text);
  if (/\.(sh|bash)$/.test(file)) {
    const vars = new Map();
    for (const m of body.matchAll(new RegExp('^\\s*(?:local\\s+|readonly\\s+|export\\s+)?(' + ID + ')=(.*dirname[^\\n]*(?:BASH_SOURCE|\\$0)[^\\n]*)$', 'gm'))) {
      vars.set(m[1], /\)"?\/\.\.(?![\w.])/.test(m[2]) ? path.posix.dirname(dir) : dir);
    }
    for (const [name, at] of vars) {
      for (const m of body.matchAll(new RegExp('\\$\\{?' + name.replace(/\$/g, '\\$') + '\\}?/([\\w./-]+)', 'g'))) add(path.posix.join(at, m[1]));
    }
    return [...out];
  }
  for (const m of body.matchAll(new RegExp('(?:\\bfrom\\s*|\\bimport\\s*\\(\\s*|\\bimport\\s+)(' + LIT + ')', 'g'))) {
    const spec = unquote(m[1]);
    if (/^\.{1,2}\//.test(spec)) add(path.posix.join(dir, spec));
  }
  for (const m of body.matchAll(new RegExp('new\\s+URL\\(\\s*(' + LIT + ')\\s*,\\s*import\\.meta\\.url\\s*\\)', 'g'))) {
    add(path.posix.join(dir, unquote(m[1])));
  }
  const marked = body.replace(DIR_EXPR, MARK);
  const anchors = anchorsOf(file, marked, roots);
  const join = new RegExp('path\\.(join|resolve)\\(\\s*(' + ID + ')\\s*((?:,\\s*(?:' + LIT + ')\\s*)+)\\)', 'g');
  for (const m of marked.matchAll(join)) {
    const value = evalJoin(anchors, m[1], m[2], m[3]);
    if (value !== null) add(value);
  }
  for (const m of marked.matchAll(new RegExp('\\$\\{(' + ID + ')\\}/([\\w./-]+)', 'g'))) {
    if (anchors.has(m[1])) add(path.posix.join(anchors.get(m[1]), m[2]));
  }
  return [...out];
}

// <file, text> -> {property: dir} for every object property this file hands one of its anchors ({scriptsRoot: SELF_ROOT}).
function handedRoots(file, text) {
  if (/\.(sh|bash)$/.test(file)) return new Map();
  const marked = stripComments(text).replace(DIR_EXPR, MARK);
  const anchors = anchorsOf(file, marked, new Map());
  const out = new Map();
  for (const m of marked.matchAll(new RegExp('[{,]\\s*(' + ID + ')\\s*:\\s*(' + ID + ')\\s*(?=[,}])', 'g'))) {
    if (m[2] !== MARK && anchors.has(m[2])) out.set(m[1], anchors.get(m[2]));
  }
  return out;
}

// <roots, read> -> the sorted closure: every file reached from roots; read(rel) gives a file's text, or null when the
// path is not a file of the tree (a directory, a missing path).
export function codeClosure(roots, read) {
  let handed = new Map();
  for (let round = 0; round < 8; round++) {
    const seen = new Map();
    const pending = [...roots];
    while (pending.length) {
      const file = pending.pop();
      if (seen.has(file)) continue;
      const text = read(file);
      if (text === null || text === undefined) continue;
      seen.set(file, String(text));
      for (const p of namedPaths(file, text, handed)) if (!seen.has(p)) pending.push(p);
    }
    const next = new Map(handed);
    for (const [file, text] of seen) for (const [k, v] of handedRoots(file, text)) if (!next.has(k)) next.set(k, v);
    if (next.size === handed.size) return [...seen.keys()].sort();
    handed = next;
  }
  throw new Error('queue-code: the handed roots did not settle in 8 rounds');
}

// A reader over the files of a checkout.
export function treeReader(root) {
  return rel => {
    try { const full = path.join(root, rel); return fs.statSync(full).isFile() ? fs.readFileSync(full, 'utf8') : null; }
    catch { return null; }
  };
}
// A reader over one commit of a repository: `git cat-file blob` (a tree or a missing path reads as null).
export function commitReader(repo, commit) {
  return rel => {
    const r = spawnSync('git', ['-C', repo, 'cat-file', 'blob', `${commit}:${rel}`], {encoding: 'utf8', maxBuffer: 64 << 20});
    return r.status === 0 ? r.stdout : null;
  };
}
