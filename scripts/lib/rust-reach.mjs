#!/usr/bin/env node
// RUST REACH (five-lanes step 1, Fable 30/11): what a change to a crate COMPILED INTO THE NODE reaches, so a ship
// runs those rows instead of the whole suite. Before this, any rust/wa-* path made required-rows answer "*" and
// ship-select pick every check: batch-d (two new host functions) paid 20-29 min per attempt for 617 checks.
//
// The graph, followed by name, deterministic:
//   changed Rust hunks -> the names they define or register (fn names and string literals with an underscore:
//   "read_range", fn append_bytes) -> the Lua files that call them (host.<name>, or the name quoted) -> the
//   rows and checks that name those Lua files (scripts/required-rows.sh and scripts/lib/ship-select.mjs, given
//   the Lua paths instead of the Rust ones).
// The crate's own cargo tests are not chosen here: scripts/fast.sh already runs the crates its diff touches.
// A manifest, the lockfile or a build script changes how everything is compiled: that is still the whole suite
// (exit 3). The full suite also runs beside the train, so a reach this misses is found there, not shipped blind.
import fs from 'node:fs';
import path from 'node:path';
import {execFileSync} from 'node:child_process';

export const NOT_THE_NODE = /^rust\/(components\/|wa-sentinel\/|browser-html\/|ui-wasm\/|vision-ocr\/)/;
export const isNodeRust = p => /^rust\//.test(p) && !NOT_THE_NODE.test(p) && !/\.md$/.test(p);
const WHOLE = /(^|\/)(Cargo\.toml|Cargo\.lock|build\.rs)$/;

// The names a Rust hunk defines or registers. Only names with an underscore (or "fn x" names): a bare word like
// "dir" or "path" would reach every Lua file and say nothing.
export function namesOf(hunkText) {
  const names = new Set();
  for (const line of String(hunkText).split('\n')) {
    if (!/^[+-]/.test(line) || /^(\+\+\+|---)/.test(line)) continue;
    for (const m of line.matchAll(/"([a-z][a-z0-9]*_[a-z0-9_]+)"/g)) names.add(m[1]);
    for (const m of line.matchAll(/\bfn ([a-z][a-z0-9_]{2,})/g)) if (m[1].includes('_')) names.add(m[1]);
  }
  return names;
}

// changed: repo paths; hunks(p): the -U0 diff text of one path; lua: [{path, text}] (the files that may call in).
export function reach({changed, hunks, lua}) {
  const out = {paths: [], reached: new Map(), whole: null, quiet: []};
  const keep = new Set();
  for (const p of changed) {
    if (!isNodeRust(p)) { keep.add(p); continue; }
    if (WHOLE.test(p)) { out.whole = `${p} changes how the node is compiled`; continue; }
    const names = namesOf(hunks(p));
    let hit = false;
    for (const name of names) {
      const callers = new RegExp(`\\bhost\\.${name}\\b|['"]${name}['"]`);
      for (const f of lua) {
        if (callers.test(f.text)) {
          hit = true; keep.add(f.path);
          if (!out.reached.has(f.path)) out.reached.set(f.path, `${p} defines ${name}, which ${f.path} calls`);
        }
      }
    }
    if (!hit) out.quiet.push(p);
  }
  out.paths = [...keep].sort();
  return out;
}

function luaFiles(root) {
  const files = [];
  const walk = dir => {
    for (const e of fs.readdirSync(path.join(root, dir), {withFileTypes: true})) {
      const p = `${dir}/${e.name}`;
      if (e.isDirectory()) { if (e.name !== 'vendor') walk(p); }
      else if (e.name.endsWith('.lua')) files.push({path: p, text: fs.readFileSync(path.join(root, p), 'utf8')});
    }
  };
  walk('lua');
  return files;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const i = process.argv.indexOf('--base');
  const base = i > 0 ? process.argv[i + 1] : null;
  if (!base) { console.error('usage: rust-reach.mjs --base <rev>   (prints the changed paths with node Rust replaced by the Lua it reaches)'); process.exit(2); }
  const git = args => execFileSync('git', args, {encoding: 'utf8', maxBuffer: 64 << 20});
  const changed = [...new Set([...git(['diff', '--name-only', base]).split('\n'), ...git(['ls-files', '--others', '--exclude-standard']).split('\n')].filter(Boolean))];
  const r = reach({changed, hunks: p => git(['diff', '-U0', base, '--', p]), lua: luaFiles('.')});
  if (r.whole) { console.error(`rust-reach: WHOLE SUITE: ${r.whole}`); process.exit(3); }
  for (const [p, why] of r.reached) console.error(`rust-reach: ${p}: ${why}`);
  for (const p of r.quiet) console.error(`rust-reach: ${p}: no name its hunks define is called from Lua - its crate's own cargo rows cover it`);
  console.log(r.paths.join('\n'));
}
