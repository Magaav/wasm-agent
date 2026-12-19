#!/usr/bin/env node
// NO LOCAL HIDES AN IMPORT (factory-root 15/12). lane-owner.mjs imported held() and its status branch declared
// `const held = leaseActive(...)`: every `status` died "held is not a function" on main 050dbd6f3, and the rows that
// ran that file never ran that branch. A name a module imports is never declared again inside it - here, across
// every scripts/ .mjs, in a second, with no row to forget.
//
// WHAT THIS CAN FAIL ON: an .mjs under scripts/ that declares (const/let/var/function/class) a name it imports.
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const walk = (dir) => fs.readdirSync(dir, {withFileTypes: true}).flatMap(e => {
  const p = path.join(dir, e.name);
  if (e.isDirectory()) return e.name === 'node_modules' || e.name.startsWith('.') ? [] : walk(p);
  return e.name.endsWith('.mjs') ? [p] : [];
});
const blank = (c) => c.replace(/[^\n]/g, ' ');
// comments and template literals are blanked, newlines kept, so a line number is the file's and code a row writes
// for a child (a template) is not this module's declaration.
const strip = (src) => src.replace(/\/\*[\s\S]*?\*\//g, blank).replace(/`(?:\\[\s\S]|[^`\\])*`/g, blank).replace(/(^|[^:'"`\\])\/\/.*$/gm, '$1');

export function hiddenImports(src) {
  const code = strip(src);
  const names = new Set();
  for (const m of code.matchAll(/^\s*import\s+([^'"]*?)\s+from\s+['"][^'"]+['"]/gm)) {
    const clause = m[1];
    const braces = /\{([^}]*)\}/.exec(clause);
    if (braces) for (const part of braces[1].split(',')) { const n = part.trim().split(/\s+as\s+/).pop().trim(); if (n) names.add(n); }
    const def = /^([A-Za-z_$][\w$]*)/.exec(clause.trim()); if (def && def[1] !== 'type') names.add(def[1]);
    const ns = /\*\s+as\s+([A-Za-z_$][\w$]*)/.exec(clause); if (ns) names.add(ns[1]);
  }
  const hits = [];
  const lines = code.split('\n');
  lines.forEach((line, i) => {
    // a declaration STARTS its line: a name inside a string, a template or a regex (code a row writes for a child) is not
    // this module's declaration.
    const decl = /^\s*(?:export\s+)?(?:async\s+)?(?:const|let|var|function\*?|class)\s+([A-Za-z_$][\w$]*)/.exec(line);
    if (decl && names.has(decl[1])) hits.push({line: i + 1, name: decl[1]});
    for (const m of line.matchAll(/^\s*(?:const|let|var)\s+\{([^}]*)\}\s*=/g)) for (const part of m[1].split(',')) {
      const n = part.split(':').pop().split('=')[0].trim(); if (names.has(n)) hits.push({line: i + 1, name: n});
    }
  });
  return hits;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  let fail = 0;
  // the rule itself, on the 15/12 shape, so a regex that stops matching is a red row and not a silent pass
  const shape = "import {held, hold} from './x.mjs';\nif (a) {\n  const held = leaseActive();\n}\n";
  if (hiddenImports(shape).length !== 1) { console.error('FAIL import-shadow: the 15/12 shape (const held over an imported held) is not caught'); fail++; }
  if (hiddenImports("import {held} from './x.mjs';\nconst lease = held();\n").length) { console.error('FAIL import-shadow: a plain use of an import is reported'); fail++; }
  const files = walk(path.join(ROOT, 'scripts'));
  for (const f of files) for (const h of hiddenImports(fs.readFileSync(f, 'utf8'))) {
    console.error(`FAIL import-shadow: ${path.relative(ROOT, f)}:${h.line} declares ${h.name}, a name this file imports`); fail++;
  }
  console.log(fail ? `import-shadow: ${fail} failure(s)` : `import-shadow ok (${files.length} files)`);
  process.exit(fail ? 1 : 0);
}
