#!/usr/bin/env node
// The shipped set is declared once (scripts/deploy-shipped.json) and read by the hook's predicate. This
// check is what keeps that declaration from drifting away from the installers, and it exists because the
// first version of the predicate *was* a hand-written list beside the installer: it missed `jobs/**`
// (which scripts/deploy.sh installs into the sentinel's job store) and `scripts/upgrade.sh` (which
// installs itself), so a child that changed what the node runs was reported as having no install impact.
// A missing class is exactly the failure this hook exists to prevent, and a list nobody re-derives is how
// it happens.
//
// The first version of THIS check then derived less than it claimed, which is the same failure one level
// up: it read only `cp -f`/`cp -R` and only the `"$ROOT/<path>"` spelling, so `"$ROOT"/<path>` (the
// quote-then-slash form deploy.sh uses for every glob), a plain `cp`, `install` and `mv` were invisible,
// and a rule whose example was absent from the tree was skipped with a note. Dropping `jobs/`,
// `scripts/whatsapp-*` or `scripts/subagent-return-*` from the manifest therefore stayed green. It now:
//
//   1. reads every copy-like line (`cp`, `cp -f`, `cp -R`, `install`, `mv`, and the loops that feed
//      them), in every quoting, and derives the tree paths they name;
//   2. resolves the installer variables whose value is a source path from the installer's own assignment
//      (falling back to a named declaration only where the value is not a tree path - a built binary);
//   3. refuses to pass a rule it cannot instantiate: a directory or glob with no example in the tree is
//      instantiated synthetically, and an exact path that neither exists nor is built by that same
//      installer is a failure naming the path - never a silent skip;
//   4. runs scripts/ship-wave.mjs and checks every file it writes;
//   5. asserts the predicate (imported from scripts/subagent-return-hook.mjs, not re-implemented) says
//      "shipped" for every derived rule and "not shipped" for a control set - so it fails both when a
//      copied path is missing and when the predicate has become "everything";
//   6. asserts every file the installers copy beside the binary is a declared PART (scripts/lib/shipped-set.mjs
//      --parts, the list upgrade.sh, a release bundle and a version folder carry), and that every lib a part
//      loads from beside itself is a part too - then drops one such lib from the declaration and asserts the
//      same reader names it, so the closure cannot go quiet (03/12: an installed rollback-node.sh without
//      lib/rollback-verify.sh exited 4 on Victor's node while this check could not see it).
//
// Usage: node scripts/check-deploy-shipped.mjs [manifest.json] [--installers <dir>]
// Exit codes: 0 ok; 1 a copied path the manifest does not cover, a rule the predicate denies, an
// uninstantiable rule, or a control path the predicate claims; 4 usage or an unreadable input.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {loadShipped, shipsToDeploy} from './subagent-return-hook.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, '..');
let checked = 0;
const notes = [];
function check(value, label) {
  if (!value) {
    process.stderr.write(`deploy-shipped: FAIL ${label}\n`);
    process.exitCode = 1;
    throw Object.assign(new Error(label), {failed: true});
  }
  checked += 1;
}
function note(text) {
  notes.push(text);
}

/// Installer variables whose value is a source path. The value is read from the installer's own
/// assignment; `declared` is used only when that value is not a tree path (a binary the installer was
/// handed, or built), and the check asserts the assignment still exists so this table cannot outlive it.
const INSTALLER_VARIABLES = {
  deploy: {
    DEPLOY_SRC: {declared: 'scripts/deploy.sh', why: 'deploy.sh installs its own copy'},
    LIB_SRC: {declared: 'scripts/lib/service-target.sh', why: 'the helper beside that copy'},
  },
  upgrade: {
    NEW: {declared: 'rust/', why: 'the binary upgrade.sh installs is built from rust/'},
    SOURCE_UI: {declared: 'ui/', why: 'the UI assets it installs'},
  },
};

/// A tree path named directly by a copy line, in any of the spellings the installers use:
/// `"$ROOT/scripts/x"`, `"$ROOT"/scripts/x`, `$ROOT/scripts/x`. The optional quote matters: the
/// quote-then-slash form is how deploy.sh spells *every glob it installs*, and missing it is why dropping
/// `jobs/`, `scripts/whatsapp-*` or `scripts/subagent-return-*` from the manifest used to stay green.
const TREE_PATH = /\$(?:ROOT|SOURCE_ROOT|SOURCE_UI)["']?\/([A-Za-z0-9._*/-]+)/g;
/// A line that installs something. `ship_file`, `cp -f`/`cp -R`/plain `cp`, `install`, `mv`, and the `for source in`
/// loops that feed them. Prose is stripped first: `install` is an English word too.
const COPY_LINE = /(^|[\s|;&({])(cp|install|mv|ship_file)\s/;
const LOOP_LINE = /for\s+(source|skill_source)\s+in\s/;

function stripComment(line) {
  const trimmed = line.trimStart();
  if (trimmed.startsWith('#')) return '';
  const cut = line.search(/(^|\s)#/);
  return cut === -1 ? line : line.slice(0, cut);
}

function assignmentValue(text, name) {
  const match = text.match(new RegExp(`(?:^|\\n)\\s*(?:export\\s+)?${name}=("[^"]*"|'[^']*'|[^\\s;]+)`));
  if (!match) return null;
  const value = match[1].replace(/^["']|["']$/g, '');
  const tree = value.match(/\$(?:ROOT|SOURCE_ROOT)\/([A-Za-z0-9._/-]+)/);
  return tree ? tree[1] : value;
}

/// The literal items a `for VAR in $LIST` loop walks, from `LIST="a b c"` in the same file; null when the
/// loop or its list is not a literal this can read.
function loopItems(text, variable) {
  const loop = text.match(new RegExp(`for\\s+${variable}\\s+in\\s+"?\\$\\{?([A-Za-z_][A-Za-z0-9_]*)\\}?"?\\s*;`));
  if (!loop) return null;
  const list = text.match(new RegExp(`^\\s*${loop[1]}="([^"$]*)"`, 'm'));
  if (!list) return null;
  const items = list[1].split(/\s+/).filter(Boolean);
  return items.length ? items : null;
}

/// A double-quoted string with a space in it is prose (`say "... looked at $ROOT/scripts/lib and ..."`), never a
/// path an installer copies: every copy in the installers quotes its paths without spaces. Read as a copy, the
/// refusal at upgrade.sh:805 ("an install of two commits ... $ROOT/scripts/lib") was a rule `scripts/lib` (03/12).
function normalizeDir(directory) {
  return String(directory).replace(/\\/g, '/').replace(/^\.\//, '');
}

function stripProse(line) {
  return line.replace(/"[^"]*"/g, (quoted) => (/\s/.test(quoted) ? '""' : quoted));
}

/// The tree path a variable is assigned from (`ROLLBACK_SRC="$ROOT/scripts/rollback-node.sh"`), or null when its
/// value is not one. A `ship_file "$ROLLBACK_SRC" ...` names no tree path on its own line, so without this every
/// file an installer ships through a variable was invisible: rollback-node.sh and release-install.sh were shipped
/// beside the binary by deploy.sh and declared nowhere (03/12).
function treeAssignment(text, name) {
  const match = text.match(new RegExp(`(?:^|\\n)\\s*(?:export\\s+)?${name}="?\\$(?:ROOT|SOURCE_ROOT)\\/([A-Za-z0-9._/-]+)"?\\s*(?:\\n|$)`));
  return match ? match[1] : null;
}

/// A rule that names a directory is that directory's files, whatever the spelling: `cp -a "$ROOT/ui" ...` and
/// `cp -a "$ROOT/scripts/." ...` copy every file under ui/ and scripts/. Read as the literal paths `ui` and
/// `scripts/.` they were asked about as files nobody declares, so the check failed on a spelling (25/11 on).
function directoryRule(rule) {
  if (rule.endsWith('/.')) return rule.slice(0, -1);
  if (!rule.endsWith('/') && !rule.includes('*')) {
    try {
      if (fs.statSync(path.join(root, rule)).isDirectory()) return `${rule}/`;
    } catch {}
  }
  return rule;
}

function installerSources(file) {
  const text = fs.readFileSync(file, 'utf8');
  const name = path.basename(file);
  const rules = new Map();
  const add = (rule, why) => {
    if (!rule || rule.includes('$')) return;
    rule = directoryRule(rule);
    if (!rules.has(rule)) rules.set(rule, why);
  };
  for (const raw of text.split(/\r?\n/)) {
    const line = stripProse(stripComment(raw));
    if (line === '' || !(COPY_LINE.test(line) || LOOP_LINE.test(line))) continue;
    for (const match of line.matchAll(TREE_PATH)) {
      // A path that ends at a loop variable (`"$ROOT/scripts/$MCP_FILE"`, 28/10) is not the directory it
      // stops at: read as `scripts/` it claimed every script was shipped. The variable is expanded from
      // its loop's literal list (`for MCP_FILE in $MCP_RUNTIME` + `MCP_RUNTIME="a b"`), one rule per item.
      // A list computed at deploy time (`scripts/lib/$module`, from the imports) keeps the directory rule (30/10).
      const tail = line.slice(match.index + match[0].length).match(/^\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?/);
      const items = tail && match[1].endsWith('/') ? loopItems(text, tail[1]) : null;
      if (items) {
        for (const item of items) add(match[1] + item, `copied by ${name} (via $${tail[1]})`);
        continue;
      }
      add(match[1], `copied by ${name}`);
    }
    if (COPY_LINE.test(line)) {
      for (const match of line.matchAll(/"\$\{?([A-Z_][A-Z0-9_]*)\}?"/g)) {
        if (['ROOT', 'SOURCE_ROOT', 'SOURCE_UI'].includes(match[1])) continue;
        const tree = treeAssignment(text, match[1]);
        if (tree) add(tree, `copied by ${name} as $${match[1]}`);
      }
    }
  }
  const variables = file.endsWith('upgrade.sh') ? INSTALLER_VARIABLES.upgrade : INSTALLER_VARIABLES.deploy;
  for (const [variable, entry] of Object.entries(variables)) {
    const value = assignmentValue(text, variable);
    check(value !== null, `${name} still assigns $${variable} (${entry.why})`);
    const resolved = value !== null && value.includes('/') && !value.startsWith('$') ? value : entry.declared;
    add(resolved, `installed by ${name} as $${variable}`);
  }
  if (file.endsWith('upgrade.sh')) {
    check(text.includes('cp -f "$0"'), 'upgrade.sh still installs itself');
    check(text.includes('"$SOURCE_ROOT"/skills/*'), 'upgrade.sh still installs skills/*');
    add('scripts/upgrade.sh', 'upgrade.sh installs itself as $0');
    add('skills/', 'installed by upgrade.sh from $SOURCE_ROOT/skills');
  }
  return rules;
}

/// The crates this installer builds, so a copied path that is not in the tree can be recognised as a
/// build output rather than an absent file: `cargo build --manifest-path "$ROOT/<crate>/Cargo.toml"`.
/// Comments are stripped first, for the same reason the copy lines are: a commented-out build line is not
/// a build, and reading one as if it were would let a copied build output pass as "the installer builds
/// it" after the build was deleted.
function builtCrates(file) {
  const crates = new Set();
  for (const raw of fs.readFileSync(file, 'utf8').split(/\r?\n/)) {
    const line = stripComment(raw);
    if (line === '') continue;
    for (const match of line.matchAll(/cargo\s+build[^\n]*--manifest-path\s+"?\$(?:ROOT|SOURCE_ROOT)\/([A-Za-z0-9._/-]+)\/Cargo\.toml/g)) {
      crates.add(match[1]);
    }
  }
  return [...crates];
}

function walk(directory, limit = 4000) {
  const out = [];
  const stack = [''];
  while (stack.length > 0 && out.length < limit) {
    const relative = stack.pop();
    let entries = [];
    try { entries = fs.readdirSync(path.join(directory, relative), {withFileTypes: true}); } catch { continue; }
    for (const entry of entries) {
      const next = relative === '' ? entry.name : `${relative}/${entry.name}`;
      if (entry.isDirectory()) stack.push(next);
      else out.push(next);
    }
  }
  return out;
}

function globMatch(rule) {
  const directory = path.dirname(path.join(root, rule));
  const pattern = path.basename(rule);
  const prefix = pattern.slice(0, pattern.indexOf('*'));
  let entries = [];
  try { entries = fs.readdirSync(directory); } catch { return null; }
  const hit = entries.filter((entry) => entry.startsWith(prefix)).sort()[0];
  return hit ? `${path.dirname(rule)}/${hit}` : null;
}

function synthesise(rule) {
  if (rule.endsWith('/')) return `${rule}probe`;
  if (rule.includes('*')) return rule.replace('*', 'probe');
  return rule;
}

/// One concrete path for a rule, or a refusal to invent one. `absent` is a failure at the call site: a
/// path an installer copies that is neither in the tree nor built by that installer is a defect, and
/// skipping it with a note is how the first version of this check let one through.
function exampleFor(rule, crates) {
  if (rule.endsWith('/')) {
    const found = walk(path.join(root, rule)).filter((entry) => entry !== '')[0];
    return found ? {example: `${rule}${found}`, how: 'from the tree'} : {example: synthesise(rule), how: 'synthesised: the directory is empty in this tree'};
  }
  if (rule.includes('*')) {
    const hit = globMatch(rule);
    return hit ? {example: hit, how: 'from the tree'} : {example: synthesise(rule), how: 'synthesised: nothing in this tree matches the rule'};
  }
  if (fs.existsSync(path.join(root, rule))) return {example: rule, how: 'from the tree'};
  if (crates.some((crate) => rule.startsWith(`${crate}/target/`))) {
    return {example: rule, how: `built by this installer (${crates.find((crate) => rule.startsWith(`${crate}/target/`))})`};
  }
  return {absent: true};
}

/// THE PARTS A COMMIT SHIPS, as the one expander reads the declaration (scripts/lib/shipped-set.mjs --parts): what
/// upgrade.sh installs beside the binary, what a release bundle carries to a tree-less node, and what a version
/// folder holds. Read here, never re-derived, so this check and the installers cannot disagree about the set.
function declaredParts(manifestFile) {
  const result = spawnSync(process.execPath, [path.join(here, 'lib', 'shipped-set.mjs'), '--parts', root, '--declaration', manifestFile],
    {encoding: 'utf8', windowsHide: true, timeout: 120000});
  check(result.status === 0, `shipped-set.mjs --parts lists the declared parts (${(result.stderr || result.error?.message || '').trim()})`);
  return new Set(result.stdout.split(/\r?\n/).filter(Boolean).map((line) => line.split('\t')[0]));
}

/// THE LIBS A SHIPPED SCRIPT LOADS FROM BESIDE ITSELF. An installed copy looks for them next to itself - the node it
/// runs on may have no checkout - so each one has to be a part too. Measured on Victor's node: an installed
/// rollback-node.sh whose scripts/lib/rollback-verify.sh was never shipped exited 4 (rollback_verify_lib_missing)
/// on the one day a rollback was needed, while every check said the deploy was complete.
///
/// "Beside" is spelled four ways in the installers, and all four are read:
///   `$(dirname "$0")/lib/x`, `$(dirname "$0")/../scripts/lib/x`, `$(cd "$(dirname "$0")/.." && pwd)/scripts/lib/x`,
///   `$(dirname "${BASH_SOURCE[0]}")/x` (a lib loading its sibling), and `$ROOT/scripts/lib/x` in a script whose
///   ROOT is assigned, unconditionally, from its own location (`ROOT="$(cd "$(dirname "$0")/.." && pwd)"`).
/// A name that ends at a variable is expanded from the literal `for VAR in a b c` list it is iterating; a reference
/// that resolves to no file under scripts/ in this tree is not a lib this check can ask about and is skipped.
const SELF = String.raw`dirname(?: --)? "(?:\$0|\$\{BASH_SOURCE\[0\]\}|\$\{BASH_SOURCE\[0\]:-\$0\})"\)`;
const BESIDE = new RegExp(`${SELF}((?:\\/[A-Za-z0-9._$/{}-]+)?)"?(?:[^)]*?pwd(?: -P)?\\))?((?:\\/[A-Za-z0-9._$/{}-]+)?)`, 'g');
const SELF_ROOT = /^ROOT="\$\(cd "\$\(dirname "\$0"\)\/\.\." && pwd\)"/m;

function inlineLoopItems(lines, index, variable) {
  for (let back = index; back >= Math.max(0, index - 8); back -= 1) {
    const loop = lines[back].match(new RegExp(`for\\s+${variable}\\s+in\\s+([^;]*);`));
    if (loop) {
      const items = loop[1].split(/\s+/).filter(Boolean);
      return items.every((item) => /^[A-Za-z0-9._-]+$/.test(item)) ? items : null;
    }
  }
  return null;
}

function besideLoads(rel) {
  let text;
  try { text = fs.readFileSync(path.join(root, rel), 'utf8'); } catch { return []; }
  const dir = path.posix.dirname(rel);
  const selfRoot = SELF_ROOT.test(text);
  const lines = text.split(/\r?\n/);
  const out = [];
  lines.forEach((raw, index) => {
    const line = stripComment(raw);
    if (line === '') return;
    const tails = [];
    for (const match of line.matchAll(BESIDE)) tails.push(`${match[1]}${match[2]}`);
    if (selfRoot) for (const match of line.matchAll(/\$\{?ROOT\}?"?((?:\/[A-Za-z0-9._$/{}-]+))/g)) tails.push(`/..${match[1]}`);
    for (const tail of tails) {
      if (tail === '') continue;
      let candidates = [tail];
      const variable = tail.match(/\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?/);
      if (variable) {
        const items = inlineLoopItems(lines, index, variable[1]);
        if (!items) continue;
        candidates = items.map((item) => tail.replace(variable[0], item));
      }
      for (const candidate of candidates) {
        const lib = path.posix.normalize(path.posix.join(dir, candidate));
        if (!lib.startsWith('scripts/')) continue;
        try { if (!fs.statSync(path.join(root, lib)).isFile()) continue; } catch { continue; }
        out.push({lib, line: index + 1});
      }
    }
  });
  return out;
}

/// Every beside-load of every shell part, against the parts. Returns the misses; the caller decides.
function besideMisses(parts) {
  const misses = [];
  for (const rel of [...parts].sort()) {
    if (!rel.startsWith('scripts/') || !/\.(sh|bash)$/.test(rel)) continue;
    for (const {lib, line} of besideLoads(rel)) {
      if (!parts.has(lib)) misses.push({script: rel, line, lib});
    }
  }
  return misses;
}

function shipWaveFiles() {
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-ship-check-'));
  try {
    const result = spawnSync(process.execPath, [path.join(here, 'ship-wave.mjs'), root, scratch], {encoding: 'utf8', windowsHide: true, timeout: 120000});
    check(result.status === 0, `ship-wave.mjs runs (${result.stderr || result.error?.message || ''})`);
    return walk(path.join(scratch, 'scripts'));
  } finally {
    fs.rmSync(scratch, {recursive: true, force: true});
  }
}

function main() {
  const argv = process.argv.slice(2);
  let manifestArg = null;
  let installersDir = here;
  let listRules = false;
  for (let index = 0; index < argv.length; index += 1) {
    if (argv[index] === '--installers') installersDir = path.resolve(argv[++index]);
    else if (argv[index] === '--list') listRules = true;
    else if (manifestArg === null) manifestArg = argv[index];
    else throw Object.assign(new Error(`unexpected argument ${argv[index]}`), {code: 4});
  }
  const shipped = loadShipped(manifestArg || undefined);
  check(!shipped.error, `the manifest is readable (${shipped.error || shipped.file})`);
  const manifest = shipped.manifest;

  const deploy = path.join(installersDir, 'deploy.sh');
  const upgrade = path.join(installersDir, 'upgrade.sh');
  check(fs.existsSync(deploy) && fs.existsSync(upgrade), `the installers are readable in ${installersDir}`);
  const crates = [...new Set([...builtCrates(deploy), ...builtCrates(upgrade)])];
  const rules = new Map([...installerSources(deploy), ...installerSources(upgrade)]);

  // `--list` is how a reviewer reads the derivation without reading this file: every rule, why it is a
  // rule, and the concrete path the predicate is asked about.
  if (listRules) {
    for (const [rule, why] of rules) {
      const resolved = exampleFor(rule, crates);
      process.stdout.write(`${rule}\t${why}\t${resolved.absent ? 'ABSENT FROM THE TREE' : `${resolved.example} (${resolved.how})`}\n`);
    }
    process.stdout.write(`crates built here: ${crates.join(', ') || 'none'}\n`);
    return;
  }

  for (const [rule, why] of rules) {
    const resolved = exampleFor(rule, crates);
    check(!resolved.absent,
      `copies ${rule} (${why}), which is not in the tree and this installer does not build it`);
    check(shipsToDeploy(resolved.example, manifest),
      `the predicate covers ${resolved.example} (rule ${rule}, ${why}, ${resolved.how})`);
    if (resolved.how !== 'from the tree') note(`rule ${rule}: checked as ${resolved.example} (${resolved.how})`);
  }

  // ONE SET. Every file the installers copy beside the binary is a declared part: what a deploy ships from a tree
  // and what a release bundle carries to a tree-less node are then the same list, and so is a version folder.
  const parts = declaredParts(shipped.file);
  check(parts.size > 0, 'the declaration expands to at least one part');
  for (const [rule, why] of rules) {
    if (!(rule.startsWith('scripts/') || rule.startsWith('config/') || rule === 'components.lock')) continue;
    if (rule.endsWith('/') || rule.includes('*')) continue;
    if (!fs.existsSync(path.join(root, rule))) continue;
    // A declared directory (ui/, lua/, jobs/, config/features/) is installed whole by its own step, not as a part.
    if ((manifest.directories || []).some((directory) => rule.startsWith(normalizeDir(directory)))) continue;
    check(parts.has(rule), `${rule} (${why}) is a declared part (scripts/lib/shipped-set.mjs --parts)`);
  }
  // THE LIBS THE PARTS LOAD FROM BESIDE THEMSELVES are parts too.
  const misses = besideMisses(parts);
  for (const miss of misses) {
    check(false, `${miss.script}:${miss.line} loads ${miss.lib} from beside itself, and it is not a declared part - an installed copy would run without it`);
  }
  // ...and that rule can still fail: take one lib a part loads from beside itself out of the parts and the same
  // reader must name it. scripts/lib/rollback-verify.sh is the one that went missing on a real node.
  const loads = [...parts].filter((rel) => /\.(sh|bash)$/.test(rel)).flatMap((rel) => besideLoads(rel).map((load) => ({...load, script: rel})));
  check(loads.length > 0, 'the parts load at least one lib from beside themselves');
  const probe = loads.find((load) => load.lib === 'scripts/lib/rollback-verify.sh') || loads[0];
  // Asked the way an omission would arrive: the same declaration without that one file, expanded by the same
  // expander, read by the same reader.
  const scratchDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-shipped-omission-'));
  try {
    const omitted = path.join(scratchDir, 'deploy-shipped.json');
    fs.writeFileSync(omitted, JSON.stringify({...manifest, files: (manifest.files || []).filter((entry) => entry !== probe.lib)}));
    const without = declaredParts(omitted);
    check(!without.has(probe.lib), `${probe.lib} is a part only because the declaration names it`);
    check(besideMisses(without).some((miss) => miss.lib === probe.lib && miss.script === probe.script),
      `the closure fails when ${probe.lib} (loaded by ${probe.script}:${probe.line}) is not shipped`);
  } finally {
    fs.rmSync(scratchDir, {recursive: true, force: true});
  }

  const fromShipWave = shipWaveFiles();
  check(fromShipWave.length > 0, 'ship-wave.mjs wrote at least one file');
  for (const file of fromShipWave) {
    check(shipsToDeploy(`scripts/${file}`, manifest), `the predicate covers scripts/${file} (written by ship-wave.mjs)`);
  }
  for (const entry of manifest.invoked_but_not_installed || []) {
    check(!shipsToDeploy(entry, manifest), `${entry} is declared as invoked but not installed, and the predicate agrees`);
  }

  // The other direction: a predicate that answers "shipped" for everything is as useless as one that
  // answers it for nothing.
  for (const control of ['docs/JOBS.md', 'tests/fixture.cjs', 'review/notes.md', 'scripts/delivery-record.mjs',
    'scripts/test-subagent-return-hook.cjs', 'scripts/ship-wave.mjs', 'scripts/lib/nested/probe.cjs', 'README.md']) {
    check(!shipsToDeploy(control, manifest), `the predicate does not claim ${control}`);
  }

  for (const text of notes) process.stderr.write(`deploy-shipped: note: ${text}\n`);
  console.log(`deploy shipped ok (${checked} checks; ${rules.size} rules from the installers, ${fromShipWave.length} from ship-wave.mjs)`);
}

try {
  main();
} catch (error) {
  if (!error.failed) {
    process.stderr.write(`deploy-shipped: ${error.stack || error}\n`);
    process.exitCode = error.code === 4 ? 4 : 4;
  }
}
