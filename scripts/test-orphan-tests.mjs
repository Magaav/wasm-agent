#!/usr/bin/env node
// The lean-tree ledger (ARCHITECTURE.md law 21): no orphan, and no retired name reachable.
//
// Measured 2026-11-11: 237 JavaScript test scripts live in `scripts/`, and 45 of them were named by no
// harness at all - so they could rot (and two WhatsApp operator tests did) while every gate stayed green.
// Measured 13-14/12 (docs/missions/factory-boring.md, item 2): superseded paths stayed alive beside the live
// ones - `wa release cut` beside `wa factory release`, a refusal hint that still pointed at the retired
// `read_many` - and the ledger looked at JavaScript tests only. A path nothing names is not coverage and not a
// feature; it is the place a new agent patches by mistake.
//
// ORPHANS. The candidates are every tracked
//   * script in `scripts/` (.sh .mjs .cjs .js .lua .py .ps1), test or not;
//   * Lua module under `lua/` (named by its file name, its require name `core.x` or its path `core/x`);
//   * job in `jobs/*.json` (named by its file name or its id, the file stem).
// A candidate is NAMED when another tracked file outside the record/prose trees (docs/, records/, review/,
// releases/, factory/module-map.json - an inventory of every path names every path - and root *.md except
// AGENTS.md and DESIGN.md) spells it as a whole word. A `scripts/test-*.lua` is named by the fast path's glob
// unless `scripts/fast-path.exclude` lists it; that listing alone does not name it (it says "not run").
//
// RETIRED NAMES. lua/core/retired.lua is the only place a retired tool or verb may live. Every name it
// retires (M.NAMES keys, `wa <M.VERBS key>`) is refused here when it appears on a non-comment line of a
// tracked code file (lua/, rust/, ui/, scripts/, skills/, jobs/, factory/) - outside retired.lua itself and
// the scripts/test-* rows that assert the refusal.
//
// THE LEDGER (`scripts/test-orphans.json`): `entries` are orphans kept on purpose, `retired_mentions` files
// allowed to spell a retired name; each with a reason. A declared entry whose file is gone, or that is no
// longer an orphan / no longer spells a retired name, is a failure: the lists only shrink, because the fix
// is to wire or delete the path - not to keep it declared forever.
//
// Exit codes: 0 the ledger matches the tree; 1 it does not; 2 unreadable input.
import fs from 'node:fs';
import path from 'node:path';
import {execFileSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import assert from 'node:assert/strict';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = process.env.WA_LEAN_TREE_ROOT ? path.resolve(process.env.WA_LEAN_TREE_ROOT) : path.resolve(here, '..');
const INVENTORY = 'scripts/test-orphans.json';
const CHECKER = 'scripts/test-orphan-tests.mjs';
const EXCLUDE = 'scripts/fast-path.exclude';
const RETIRED = 'lua/core/retired.lua';

let tracked;
try {
  tracked = execFileSync('git', ['-C', root, 'ls-files', '-z'], {maxBuffer: 1 << 28}).toString('utf8').split('\0').filter(Boolean);
} catch (error) {
  console.error(`orphan-tests: cannot list the tracked tree at ${root}: ${error.message}`);
  process.exit(2);
}
const isFile = rel => { try { return fs.lstatSync(path.join(root, rel)).isFile(); } catch { return false; } };
const files = tracked.filter(isFile);

const candidates = files.filter(f =>
  /^scripts\/[^/]+\.(sh|mjs|cjs|js|lua|py|ps1)$/.test(f) || /^lua\/.+\.lua$/.test(f) || /^jobs\/[^/]+\.json$/.test(f)).sort();
assert(candidates.length > 0, 'no candidates found; wrong root?');

const RECORD = f => /^(docs|records|review|releases)\//.test(f) || f === 'factory/module-map.json' || f === INVENTORY
  || (/^[^/]+\.md$/.test(f) && !/^(AGENTS|DESIGN)\.md$/.test(f));
const BINARY = /\.(png|jpe?g|gif|ico|wasm|woff2?|ttf|gz|zip|tgz|lock|svg|pdf|bin|db|sqlite)$/i;
const readers = files.filter(f => !RECORD(f) && !BINARY.test(f)).map(f => {
  let text = '';
  try { const st = fs.statSync(path.join(root, f)); if (st.size < 4 << 20) text = fs.readFileSync(path.join(root, f), 'utf8'); } catch {}
  return [f, text];
});
const excluded = new Set((fs.existsSync(path.join(root, EXCLUDE)) ? fs.readFileSync(path.join(root, EXCLUDE), 'utf8') : '')
  .split('\n').map(l => l.replace(/#.*/, '').trim()).filter(Boolean).map(l => path.basename(l.split(/\s+/)[0])));
const esc = s => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

function keysOf(f) {
  const base = path.basename(f), keys = [base];
  if (f.startsWith('lua/')) {
    const mod = f.slice(4).replace(/\.lua$/, '').replace(/\/init$/, '');
    keys.push(mod, mod.replace(/\//g, '.'));
  }
  if (f.startsWith('jobs/')) keys.push(base.replace(/\.json$/, ''));
  return keys;
}
// One pass over the readers: every whole word (a path, a file name, a require name) and every suffix of it after
// a '/', mapped to the files that spell it. A candidate is named when one of its keys maps to another file.
const spelledBy = new Map();
for (const [reader, text] of readers) {
  if (reader === CHECKER || reader === EXCLUDE) continue;
  for (const match of text.matchAll(/[A-Za-z0-9_][A-Za-z0-9_.\/-]*/g)) {
    const word = match[0].replace(/[./-]+$/, '');
    const forms = [word];
    for (let i = word.indexOf('/'); i >= 0; i = word.indexOf('/', i + 1)) forms.push(word.slice(i + 1));
    for (const form of forms) {
      let set = spelledBy.get(form);
      if (!set) spelledBy.set(form, set = new Set());
      if (set.size < 2) set.add(reader);
    }
  }
}
// A glob names what it matches (deploy.sh installs "$ROOT"/jobs/whatsapp-*.json): a path pattern whose last part
// starts with a literal word ending in '-' or '_' (`whatsapp-*`, never a bare `release*`). `scripts/test-*` is not one of them - the fast path's own glob is read above, with
// its exclude list, and would otherwise name every row it refuses to run.
const globs = [];
for (const [reader, text] of readers) {
  if (reader === CHECKER || reader === EXCLUDE) continue;
  for (const match of text.matchAll(/[A-Za-z0-9_.-]*\/[A-Za-z0-9_.\/-]*\*[A-Za-z0-9_.*-]*/g)) {
    const glob = match[0].replace(/^\/+/, '');
    const last = glob.slice(glob.lastIndexOf('/') + 1);
    if (!/^[A-Za-z0-9_][A-Za-z0-9_.-]{2,}[-_]\*/.test(last) || last.startsWith('test')) continue;
    globs.push([reader, new RegExp('(^|/)' + glob.split('*').map(esc).join('[^/]*') + '$')]);
  }
}
const orphans = [];
for (const f of candidates) {
  if (/^scripts\/test-[^/]+\.lua$/.test(f) && !excluded.has(path.basename(f))) continue; // the fast path's glob runs it
  const named = keysOf(f).some(key => [...(spelledBy.get(key) || [])].some(reader => reader !== f))
    || globs.some(([reader, re]) => reader !== f && re.test(f));
  if (!named) orphans.push(f);
}

// The retired names, read from their one owner.
let retiredText;
try { retiredText = fs.readFileSync(path.join(root, RETIRED), 'utf8'); } catch (error) {
  console.error(`orphan-tests: cannot read ${RETIRED}: ${error.message}`); process.exit(2);
}
const block = (name) => { const m = retiredText.match(new RegExp('M\\.' + name + '\\s*=\\s*\\{([\\s\\S]*?)\\n\\}')); return m ? m[1] : ''; };
const retiredTools = [...block('NAMES').matchAll(/^\s*([a-z_]+)\s*=/gm)].map(m => m[1]);
const retiredVerbs = [...block('VERBS').matchAll(/^\s*\[\s*"([^"]+)"\s*\]\s*=/gm)].map(m => 'wa ' + m[1]);
assert(retiredTools.length > 0 && retiredVerbs.length > 0, `${RETIRED}: no retired names parsed (M.NAMES / M.VERBS moved?)`);
const retiredRe = new RegExp('(\\b(' + retiredTools.map(esc).join('|') + ')\\b)|(' + retiredVerbs.map(esc).join('|') + ')(?![A-Za-z0-9_-])');
const COMMENT = /^\s*(--|\/\/|#|\*|\/\*)/;
const CODE = f => /^(lua|rust|ui|scripts|skills|jobs|factory)\//.test(f) && !/\.md$/.test(f);
const retiredHits = new Map();
for (const [f, text] of readers) {
  if (!CODE(f) || f === RETIRED || f === CHECKER || /^scripts\/test-[^/]+$/.test(f)) continue;
  const lines = text.split('\n');
  for (let i = 0; i < lines.length; i++) {
    if (COMMENT.test(lines[i]) || !retiredRe.test(lines[i])) continue;
    if (!retiredHits.has(f)) retiredHits.set(f, `${f}:${i + 1}: ${lines[i].trim().slice(0, 140)}`);
  }
}

let ledger;
try { ledger = JSON.parse(fs.readFileSync(path.join(root, INVENTORY), 'utf8')); } catch (error) {
  console.error(`orphan-tests: cannot read ${INVENTORY}: ${error.message}`); process.exit(2);
}
const failures = [];
function judge(list, kind, isStill, what) {
  const seen = new Set();
  for (const entry of list) {
    const file = String(entry.file || '');
    if (seen.has(file)) failures.push(`${INVENTORY}: ${file} is declared twice in ${kind}`);
    seen.add(file);
    if (String(entry.reason || '').trim().length < 20) failures.push(`${file}: needs a reason (one sentence, at least 20 characters)`);
    if (!isFile(file)) failures.push(`${file}: declared in ${kind}, but the file is gone - delete the entry`);
    else if (!isStill(file)) failures.push(`${file}: declared in ${kind}, but it is no longer ${what} - delete the entry (the list only shrinks)`);
  }
  return seen;
}
const declared = judge(ledger.entries || [], 'entries', f => orphans.includes(f), 'an orphan (something names it now)');
const allowed = judge(ledger.retired_mentions || [], 'retired_mentions', f => retiredHits.has(f), 'spelling a retired name');
for (const f of orphans) if (!declared.has(f))
  failures.push(`${f}: orphaned - nothing names it. Wire it into a harness, delete it (law 21), or declare why in ${INVENTORY} entries`);
for (const [f, where] of retiredHits) if (!allowed.has(f))
  failures.push(`${where}: a retired name (${RETIRED}) is reachable here - use the live one, or declare why in ${INVENTORY} retired_mentions`);

const summary = `${candidates.length} paths, ${orphans.length} orphaned, ${retiredHits.size} file(s) spelling a retired name`;
if (failures.length) {
  for (const failure of failures) console.error(`FAIL ${failure}`);
  console.error(`orphan-tests: FAIL (${summary})`);
  process.exit(1);
}
console.log(`orphan-tests ok (${summary}, each declared with a reason)`);
