#!/usr/bin/env node
// A GIT MERGE DRIVER FOR factory/module-map.json (15/12): every branch appends its modules to one 60k-line JSON file,
// so two parallel branches almost always "conflict" there - change/factory-root-again was refused at the door
// (#612) on that file alone after a 20-minute proof, and every such refusal is a re-prove. The file is a list of
// modules keyed by id, so it merges by id:
//   a module only one side added or changed is taken from that side; one side deleted and the other left alone is
//   deleted; both changed the same module: paths and checks are united, and any other field that both set
//   differently is a REAL conflict - exit 1, git marks the file conflicted exactly as before.
// Usage (git runs it): node module-map-merge.mjs <base> <ours, written in place> <theirs>
// Turned on per command by scripts/lib/merge-drivers.mjs (-c merge.wa-module-map.driver=...); .gitattributes names
// it, and a git with no such config merges the file as text, as it always did.
import fs from 'node:fs';
const [basePath, oursPath, theirsPath] = process.argv.slice(2);
const read = p => { try { return JSON.parse(fs.readFileSync(p, 'utf8')); } catch { return null; } };
const base = read(basePath) || {modules: []}, ours = read(oursPath), theirs = read(theirsPath);
if (!ours || !theirs || !Array.isArray(ours.modules) || !Array.isArray(theirs.modules)) process.exit(1);
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
for (const k of new Set([...Object.keys(ours), ...Object.keys(theirs)])) {
  if (k === 'modules') continue;
  if (!same(ours[k], theirs[k]) && !same(theirs[k], base[k])) {
    if (same(ours[k], base[k])) ours[k] = theirs[k]; else process.exit(1);
  }
}
const byId = list => new Map((list || []).map(m => [m.id, m]));
const B = byId(base.modules), O = byId(ours.modules), T = byId(theirs.modules);
const out = [];
const ids = [...ours.modules.map(m => m.id), ...theirs.modules.map(m => m.id).filter(id => !O.has(id))];
for (const id of ids) {
  const b = B.get(id), o = O.get(id), t = T.get(id);
  if (o && t) {
    if (same(o, t) || same(t, b)) { out.push(o); continue; }
    if (same(o, b)) { out.push(t); continue; }
    const m = {...o};
    for (const k of new Set([...Object.keys(o), ...Object.keys(t)])) {
      if (same(o[k], t[k])) continue;
      if ((k === 'paths' || k === 'checks') && (Array.isArray(o[k]) || Array.isArray(t[k]))) {
        const gone = new Set((b?.[k] || []).filter(x => !(o[k] || []).includes(x) || !(t[k] || []).includes(x)));
        m[k] = [...new Set([...(o[k] || []), ...(t[k] || [])])].filter(x => !gone.has(x));
        continue;
      }
      if (same(o[k], b?.[k])) m[k] = t[k]; else if (!same(t[k], b?.[k])) process.exit(1);
    }
    out.push(m);
  } else if (o) {          // theirs lacks it: they deleted it (if base had it) - unless we changed it
    if (!b) out.push(o); else if (!same(o, b)) process.exit(1);
  } else if (t) {
    if (!b) out.push(t); else if (!same(t, b)) process.exit(1);
  }
}
ours.modules = out;
fs.writeFileSync(oursPath, JSON.stringify(ours, null, 2) + '\n');
