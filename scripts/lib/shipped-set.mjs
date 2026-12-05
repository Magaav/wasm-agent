#!/usr/bin/env node
// WHICH PARTS THIS COMMIT SHIPS, ONE LIST (mission an-install-is-one-commit, 02/12).
//
// WHY. `scripts/deploy-shipped.json` already declares what a deploy installs, and
// `scripts/check-deploy-shipped.mjs` keeps that declaration honest against the two installers. What nothing had
// was the SAME list as the concrete files of a tree: `scripts/upgrade.sh` ships the binary, the Lua tree, the UI
// and the skills and ships no script at all, so an upgrade re-baselined installed.txt onto a commit whose
// scripts the install did not have (measured on avell 02/12: the install held `scripts/deploy.sh` blob 990b7749,
// installed.txt named 81611d2a whose blob is 6d4c8a1d, and verify-install could only say "differs from the tree").
//
// So the declaration is expanded HERE, once, into the files a parts tree actually carries, and both installers
// and the verifier read this and not a list of their own. A declared exact file the tree does not carry is a
// refusal, not a skip: a tree that declares scripts/deploy.sh and has none cannot install a running node.
//
//   node scripts/lib/shipped-set.mjs --parts <tree>    -> `<rel>\t<scope>` per line (scope: install|config)
//   node scripts/lib/shipped-set.mjs --check <tree>    -> the problems only, one per line; exit 1 when any
//   node scripts/lib/shipped-set.mjs --missing <tree>  -> the declared paths this tree lacks; exit 2 when any
//
// Exit codes: 1 the declaration or its use is wrong (no manifest, unreadable, unknown mode); 2 a declared part
// is missing from this tree. `--parts` exits 0 only when the set is non-empty and complete.
import fs from 'node:fs';
import path from 'node:path';

const DECLARATION = 'scripts/deploy-shipped.json';
// WHERE A DECLARED PATH LANDS. Everything the manifest declares is installed under the install directory, except
// the skills, which upgrade.sh writes into the runtime home's `skills/` (the directory the node reads). Kept here
// so an installer and the verifier cannot disagree about a destination either.
const CONFIG_PREFIXES = ['skills/'];
// A declaration entry that is a DIRECTORY rather than a file: the install takes the files under it, flat.
const DIRECTORIES = new Set(['scripts/lib/']);
// Files a deploy installs that are not under scripts/: the trust roots, and the pins it verified.
const EXTRAS = ['config/release-keys.txt', 'components.lock'];

function refuse(msg, code = 1) {
  process.stderr.write(`shipped-set: ${msg}\n`);
  process.exit(code);
}

const argv = process.argv.slice(2);
// `--declaration <file>`: expand THAT declaration against the tree instead of the tree's own - how
// scripts/check-deploy-shipped.mjs asks about the manifest it was handed (an omission fixture, or the tree's file).
let declarationFile = null;
const declarationAt = argv.indexOf('--declaration');
if (declarationAt !== -1) {
  declarationFile = argv[declarationAt + 1];
  if (!declarationFile) refuse('--declaration needs a file');
  argv.splice(declarationAt, 2);
}
const mode = argv[0] && argv[0].startsWith('--') ? argv.shift() : '--parts';
const tree = argv[0];
if (!tree) refuse('no tree named (usage: shipped-set.mjs [--parts|--check|--missing] <tree>)');
if (!['--parts', '--check', '--missing'].includes(mode)) refuse(`unknown mode ${mode}`);

/** Is this a parts tree at all? The declaration beside its scripts is what says so: a release directory that
 *  carries only assets, and a fixture that copies upgrade.sh and its libs, are not parts trees. */
export function isPartsTree(root) {
  try {
    return fs.statSync(path.join(root, DECLARATION)).isFile();
  } catch {
    return false;
  }
}

function readDeclaration(root) {
  try {
    return JSON.parse(fs.readFileSync(declarationFile ? path.resolve(declarationFile) : path.join(root, DECLARATION), 'utf8'));
  } catch (e) {
    refuse(`${declarationFile || DECLARATION} is not readable as JSON in ${root} (${e.code || e.message}) - a parts tree carries the declaration that says what it installs`);
  }
}

function filesIn(root, rel) {
  try {
    return fs
      .readdirSync(path.join(root, rel), {withFileTypes: true})
      .filter((e) => e.isFile())
      .map((e) => e.name)
      .sort();
  } catch {
    return [];
  }
}

function walk(root, dir) {
  const out = [];
  const stack = [dir];
  while (stack.length) {
    const cur = stack.pop();
    let entries;
    try {
      entries = fs.readdirSync(path.join(root, cur), {withFileTypes: true});
    } catch {
      continue;
    }
    for (const e of entries) {
      const rel = `${cur}/${e.name}`;
      if (e.isDirectory()) stack.push(rel);
      else if (e.isFile()) out.push(rel);
    }
  }
  return out;
}

/** The declared set, expanded against this tree. */
function expand(root) {
  const decl = readDeclaration(root);
  const out = new Set();
  const missing = [];

  for (const entry of decl.files || []) {
    if (DIRECTORIES.has(entry) || (decl.directories || []).includes(entry)) continue;
    // A glob spelled in BOTH lists (scripts/lib/* is in files[] and globs[]): the globs loop owns it.
    if (entry.includes('*')) continue;
    if (fs.existsSync(path.join(root, entry))) out.add(entry);
    else missing.push(entry);
  }
  for (const glob of decl.globs || []) {
    const dir = path.posix.dirname(glob);
    // `scripts/lib/*` IS NOT A FILE GLOB FOR THE INSTALL. The declaration documents it as the predicate's
    // over-inclusion ("the whole flat directory is treated as shipped") because that directory also holds tests
    // and benches; the files a deploy installs from it are the ones files[] names, plus the `./lib/<name>`
    // imports the shipped scripts actually write - the same rule deploy.sh derives at ship time (below).
    if (dir === 'scripts/lib') continue;
    const name = path.posix.basename(glob);
    const prefix = name.endsWith('*') ? name.slice(0, -1) : name;
    for (const file of filesIn(root, dir).filter((f) => f.startsWith(prefix))) out.add(`${dir}/${file}`);
  }
  for (const entry of decl.wave_closure_files || []) {
    if (fs.existsSync(path.join(root, entry))) out.add(entry);
    else missing.push(entry);
  }
  for (const extra of EXTRAS) {
    if (fs.existsSync(path.join(root, extra))) out.add(extra);
    else missing.push(extra);
  }
  // THE MODULES THE SHIPPED SCRIPTS IMPORT, derived from the imports rather than listed by hand: deploy.sh's own
  // rule, and the one that put `whatsapp-read.mjs` in an install with no `scripts/lib`. A shipped script naming
  // `./lib/x` whose x the tree does not carry is a broken install, so it is a missing part here too.
  for (const rel of [...out]) {
    if (!rel.startsWith('scripts/') || rel.startsWith('scripts/lib/')) continue;
    let text;
    try {
      text = fs.readFileSync(path.join(root, rel), 'utf8');
    } catch {
      continue;
    }
    for (const match of text.matchAll(/\.\/lib\/([A-Za-z0-9_-][A-Za-z0-9._-]*)/g)) {
      const lib = `scripts/lib/${match[1]}`;
      if (fs.existsSync(path.join(root, lib))) out.add(lib);
      else missing.push(lib);
    }
  }
  // THE SKILLS the node reads live in the CONFIG directory, and they are part of this commit too: a deploy installs
  // them, so they are declared here and the manifest records them under the config scope (scripts/lib/shipped-
  // manifest.sh's CONFIG_PREFIXES). A part the user edited is still replaced - the existing behaviour - but the
  // stage step keeps their copy beside it and says so.
  for (const rel of walk(root, 'skills')) out.add(rel);
  return {files: [...out].sort(), missing: [...new Set(missing)].sort()};
}

const {files, missing} = expand(tree);
if (mode === '--missing') {
  for (const rel of missing) process.stdout.write(`${rel}\n`);
  process.exit(missing.length ? 2 : 0);
}
if (mode === '--check') {
  let bad = 0;
  for (const rel of missing) {
    process.stdout.write(`missing part: ${rel}\n`);
    bad += 1;
  }
  if (files.length === 0) {
    process.stdout.write(`no parts: ${tree} declares nothing to install\n`);
    bad += 1;
  }
  process.exit(bad ? 2 : 0);
}
for (const rel of files) {
  const scope = CONFIG_PREFIXES.some((p) => rel.startsWith(p)) ? 'config' : 'install';
  process.stdout.write(`${rel}\t${scope}\n`);
}
process.exit(files.length ? 0 : 2);
