#!/usr/bin/env node
// records-from-ledger: write records/rows.tsv from what the rows REALLY READ, as the fast-path ledger recorded it.
//
// WHY (factory-steps-1-3 item C, measured 09/12). records/rows.tsv was recorded once, on 02/12 at tree 852a101f209c,
// by a recorder that lived in a mission directory. scripts/lib/recorded-readers.sh treats every row whose file changed
// since that tree - or that has no line - as reading everything, so every selection carried a floor of ~60 rows
// (scripts/required-rows.sh --paths scripts/test-factory-door.lua -> 68 rows, 107 "selected whatever the diff is").
// Meanwhile the fast path's ledger (scripts/lib/fast-ledger.sh, <home>/.wasm-agent/ledger) has stored, for every
// row that ran and passed, the tree files it read and the sha256 of each (`i T0:<path> f:<sha256>`), on every proof
// and health run since 06/12. This turns that into the record the reader already understands.
//
// WHAT A LINE MEANS. For each Lua row, the newest ledger record is used ONLY when every tree file it read still has
// that exact content at --rev; then the line says "at --rev, this row reads exactly these files". A row whose newest
// record names a file that moved since gets no line - and a row with no line is selected always by the reader, which
// is the honest answer for a row nobody measured on these bytes. A record never narrows a selection; it may only
// widen it (the reader's rule, unchanged).
//
//   node scripts/records-from-ledger.mjs [--store DIR] [--rev REV] [--out FILE]
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import {execFileSync} from 'node:child_process';

const args = process.argv.slice(2);
const opt = (n, d) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : d; };
const STORE = opt('--store', path.join(process.env.WASM_AGENT_HOME || os.homedir(), '.wasm-agent', 'ledger'));
const REV = execFileSync('git', ['rev-parse', opt('--rev', 'HEAD')], {encoding: 'utf8'}).trim();
const OUT = opt('--out', 'records/rows.tsv');
const rowsDir = path.join(STORE, 'rows');
if (!fs.existsSync(rowsDir)) { console.error(`records-from-ledger: no ledger at ${rowsDir}`); process.exit(2); }

// The tree at REV: path -> blob sha, and the content sha256 on demand.
const blobs = new Map();
for (const e of execFileSync('git', ['ls-tree', '-r', '-z', '--full-tree', REV], {maxBuffer: 1 << 28}).toString('utf8').split('\0')) {
  const tab = e.indexOf('\t'); if (tab < 0) continue;
  const meta = e.slice(0, tab).split(' '); if (meta[1] !== 'blob') continue;
  blobs.set(e.slice(tab + 1), meta[2]);
}
const contentSha = new Map();
const sha256At = (p) => {
  if (contentSha.has(p)) return contentSha.get(p);
  const blob = blobs.get(p); let v = null;
  // THE BYTES A CHECKOUT WRITES, not the raw blob (measured 09/12): review-lua.ps1 is checked out with CRLF line ends, so
  // every row that read it was "stale" against the blob while the tree it ran on was exactly main.
  if (blob) v = crypto.createHash('sha256').update(execFileSync('git', ['cat-file', '--filters', `${REV}:${p}`], {maxBuffer: 1 << 28})).digest('hex');
  contentSha.set(p, v); return v;
};

// Newest record per Lua row, chosen from the file header only (the store is large).
const newest = new Map();
const buf = Buffer.alloc(256);
for (const d of fs.readdirSync(rowsDir)) {
  const dir = path.join(rowsDir, d);
  let files; try { files = fs.readdirSync(dir); } catch { continue; }
  for (const f of files) {
    if (!f.endsWith('.rec')) continue;
    const at = Number(f.split('-')[0]); if (!Number.isFinite(at)) continue;
    const p = path.join(dir, f);
    const fd = fs.openSync(p, 'r'); const n = fs.readSync(fd, buf, 0, 256, 0); fs.closeSync(fd);
    const m = buf.toString('utf8', 0, n).match(/^name\tlua:(scripts\/[^\n\t]+\.lua)\n/);
    if (!m) continue;
    if (!newest.has(m[1])) newest.set(m[1], []);
    newest.get(m[1]).push({at, file: p});
  }
}

const lines = []; const skipped = []; let noFile = 0;
// THE NEWEST RECORD THAT FITS THIS TREE (measured 09/12): rows run in branch proofs too, so a row's newest record can
// be of a branch's tree; its records are tried newest first, and the first one whose every tracked input still has
// its recorded content here is the one written.
const fit = (file) => {
  const inputs = new Set(), dirs = new Set(); let stale = null;
  for (const l of fs.readFileSync(file, 'utf8').split('\n')) {
    if (!l.startsWith('i\tT0:')) continue;
    const [, ref, mark = ''] = l.split('\t');
    const rel = ref.slice(3);
    if (mark === 'D') { dirs.add(rel); continue; }
    if (!mark.startsWith('f:')) continue;
    if (!blobs.has(rel)) continue;
    if (sha256At(rel) !== mark.slice(2)) { stale = rel; break; }
    inputs.add(rel);
  }
  return {inputs, dirs, stale};
};
for (const [row, recs] of [...newest].sort()) {
  if (!blobs.has(row)) { noFile++; continue; }  // a row that is not in this tree
  recs.sort((a, b) => b.at - a.at);
  let got = null, lastStale = null;
  for (const r of recs.slice(0, 40)) { const f = fit(r.file); if (!f.stale) { got = f; break; } lastStale = lastStale || f.stale; }
  if (!got) { skipped.push(`${row} (${lastStale})`); continue; }
  const {inputs, dirs} = got; const stale = null;
  const sorted = [...inputs].sort();
  const digest = crypto.createHash('sha256').update(sorted.map(p => p + '\t' + blobs.get(p)).join('\n')).digest('hex');
  lines.push([row, digest, sorted.join(' '), [...dirs].sort().join(' ')].join('\t'));
}
const header = [
  '# generator scripts/records-from-ledger.mjs',
  `# run ${new Date().toISOString()}: ${lines.length} Lua row(s) from the fast-path ledger (${STORE}), each the newest record whose every tree input still has its recorded content at the tree below; ${skipped.length} row(s) whose newest record read a file that moved since get no line (the reader selects them always)`,
  `# tree ${REV}`,
  '# schema 1: <row>\t<digest>\t<inputs (space separated, tree relative)>\t<directories the row listed>',
];
fs.writeFileSync(OUT, header.join('\n') + '\n' + lines.join('\n') + '\n');
console.log(`records-from-ledger: ${lines.length} row(s) written at ${REV.slice(0, 12)}; ${skipped.length} skipped (an input moved since the newest record); ${noFile} ledger row(s) not in this tree; ${newest.size} Lua row(s) in the ledger`);
if (skipped.length) console.log('skipped (first 10): ' + skipped.slice(0, 10).join(', '));
