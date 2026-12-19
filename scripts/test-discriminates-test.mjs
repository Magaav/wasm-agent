#!/usr/bin/env node
// scripts/test-discriminates.sh, judged by the only thing that matters about it: does it separate a test
// that would have caught a bug from one that would not?
//
// Review r1 found both directions wrong, and each case below is one of its MUSTs:
//   MUST 1a  a missing symbol on the base is a NON-blocking new-symbol row
//   MUST 1b  assertion markers are checked BEFORE the missing-code markers
//   MUST 1c  a MODIFIED test whose verdict did not change is unchanged-verdict, not a blocker
//   MUST 1d  SKIP is a skipped row, never exit 3
//   MUST 2   a test's OWN path in its header is not "new code"; a test that PASSES is never new-symbol
//   MUST 3   every changed test gets a row: test-a/test-b -> 2 rows
//   MUST 4   a rust/ change makes the Lua rows unrevertable, and a PATH wa is never used
//   MUST 5   Refactor-only in a round of several branches is refused by name
//
// Hermetic: a scratch Git repository, a scratch HOME, no node, no network, no binary. The subject needs
// no wa to judge a shell fixture, which keeps this check cheap enough for the land step.
//
// Where it runs: scripts/fast.sh (contract checks) and scripts/gate-checks.mjs ("discrimination").
import {execFileSync, spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, '..');
const SUBJECT = path.join(root, 'scripts/test-discriminates.sh');
if (!fs.existsSync(SUBJECT)) { console.error('FAIL the subject is missing: ' + SUBJECT); process.exit(1); }

const home = fs.mkdtempSync(path.join(os.tmpdir(), 'disc-home-'));
const repo = path.join(home, 'fixture');
fs.mkdirSync(repo, {recursive: true});
// The node's temp root lives INSIDE the operator store in real life ($HOME/.wasm-agent/tmp), and the fixture
// copies that on purpose: the row homes used to be made under it, which is a home the guard must refuse.
const tmpdir = path.join(home, 'tmp');
fs.mkdirSync(tmpdir, {recursive: true});
const env = {...process.env, HOME: home, WASM_AGENT_HOME: home, TMPDIR: tmpdir,
  WASM_AGENT_TMPDIR: path.join(home, '.wasm-agent', 'tmp')};
for (const k of ['WASM_AGENT_VAULT_URL', 'WASM_AGENT_VAULT_DIR', 'WASM_AGENT_DB', 'WASM_AGENT_RENDEZVOUS',
  'WASM_AGENT_RELAY', 'WA_BIN', 'WA_FAST_BIN', 'WA_DISCRIMINATE_LOGS', 'WA_HOME_BEFORE_OVERRIDE',
  'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_OBJECT_DIRECTORY']) delete env[k];

const git = (...args) => execFileSync('git', args, {cwd: repo, env, encoding: 'utf8'});
const write = (rel, text) => {
  const full = path.join(repo, rel);
  fs.mkdirSync(path.dirname(full), {recursive: true});
  fs.writeFileSync(full, text);
};
const commit = message => { git('add', '-A'); git('commit', '-qm', message); };
let branch = 'main';
function change(name, message, files) {
  branch = 'change/' + name;
  git('checkout', '-qB', branch, 'main');
  for (const [file, text] of Object.entries(files)) {
    if (text === null) git('rm', '-q', file);
    else write(file, text);
  }
  commit(message);
}

let failed = 0, checks = 0;
function ok(condition, label) {
  checks++;
  if (!condition) { failed++; console.error(`FAIL ${branch}: ${label}`); }
}
function run(status, args) {
  const r = spawnSync('bash', [SUBJECT, '--repo', repo, ...args], {cwd: home, env, encoding: 'utf8'});
  if (r.error) throw r.error;
  ok(r.status === status, `expected exit ${status}, got ${r.status ?? r.signal}: ${r.stderr || r.stdout}`);
  return r;
}

// Count the wire rows BEFORE indexing by file: a duplicate verdict must not overwrite its twin.
function judge(status, expected, args = ['main']) {
  const {stdout, stderr} = run(status, args);
  const rows = stdout.split('\n').filter(l => l.includes('\t') && !l.startsWith('test-discriminates:'))
    .map(l => l.split('\t'));
  ok(rows.length === Object.keys(expected).length, `unexpected row count: ${JSON.stringify(rows)}`);
  const reasons = {};
  for (const [file, verdict] of Object.entries(expected)) {
    const matches = rows.filter(r => r[1] === 'scripts/test-' + file);
    ok(matches.length === 1 && matches[0][0] === verdict && !!matches[0][2],
      `expected one ${verdict} row for ${file}: ${JSON.stringify(matches)}`);
    reasons[file] = matches[0]?.[2] ?? '';
  }
  return {stdout, stderr, reasons};
}

try {
  git('init', '-q', '-b', 'main', '.');
  git('config', 'user.email', 'fixture@example.invalid');
  git('config', 'user.name', 'fixture');
  write('lua/knob.txt', 'VALUE=old\n');
  write('scripts/test-existing.sh', 'echo ok\n');
  commit('base');

  // A PATH fallback must be visible even if the launcher ignores the command's exit status.
  const bin = path.join(home, 'bin');
  fs.mkdirSync(bin);
  env.PATH = bin + path.delimiter + env.PATH;
  env.WA_PATH_WITNESS = path.join(home, 'path-wa-ran');
  fs.writeFileSync(path.join(bin, 'wa'), '#!/bin/sh\n: > "$WA_PATH_WITNESS"\nexit 91\n', {mode: 0o755});

  change('fix', 'the fix', {
    'lua/knob.txt': 'VALUE=new\n',
    'scripts/test-good.sh': 'grep -q VALUE=new lua/knob.txt || { echo "FAIL: the knob is still old"; exit 1; }\n',
    'scripts/test-vacuous.sh': 'echo everything is fine\n',
    'scripts/test-loaderror.sh': 'source lua/does-not-exist.sh\n',
    // MUST 1b: the message says "missing", but this is an ASSERTION that fired - it must discriminate.
    'scripts/test-says-missing.sh': 'grep -q VALUE=new lua/knob.txt || { echo "FAIL: the new value is missing"; exit 1; }\n',
    // MUST 9: a runner that PRINTS the line it failed on - python's traceback names `line 2` - and a row
    // that blocks must carry it, or the operator hunts for the line in a log nobody kept.
    'scripts/test-site.py': "knob = open('lua/knob.txt').read()\nassert 'VALUE=new' in knob, 'the knob is still old'\n",
    // MUST 1d: a test that skips itself on this machine.
    'scripts/test-skips.sh': 'echo "SKIP no fixture here"; exit 0\n',
  });
  {
    const {stdout, reasons} = judge(1, {
      'good.sh': 'discriminates', 'vacuous.sh': 'does-not', 'loaderror.sh': 'new-symbol',
      'says-missing.sh': 'discriminates', 'skips.sh': 'skipped', 'site.py': 'discriminates',
    });
    ok(/line 2 of the test/.test(reasons['site.py']), 'MUST 9: missing Python assertion site');
    ok(/^test-discriminates: log for scripts\/test-vacuous\.sh/m.test(stdout), 'MUST 9b: missing blocker log');
    ok(/it does not catch this change/.test(reasons['vacuous.sh']), 'vacuous row says why');
    for (const [dir, prefix] of [[env.WASM_AGENT_TMPDIR, 'discriminates-'], [tmpdir, 'discriminates-homes-']]) {
      ok(!fs.readdirSync(dir).some(n => n.startsWith(prefix)), `scratch leaked in ${dir}`);
    }
  }

  change('test-only', 'fix a test only', {'scripts/test-existing.sh': 'echo ok # a comment fixed\n'});
  const modified = judge(0, {'existing.sh': 'unchanged-verdict'});
  ok(/does not block/.test(modified.reasons['existing.sh']), 'MUST 1c: modified row explains why');

  change('self-named', 'a self-named test', {
    'scripts/test-self.sh': '#!/usr/bin/env bash\n# scripts/test-self.sh: a test for a value the fix changes.\ngrep -q VALUE=new2 lua/knob.txt || { echo "FAIL: the value is old"; exit 1; }\n',
    'lua/knob.txt': 'VALUE=new2\n',
  });
  judge(0, {'self.sh': 'discriminates'});

  change('two-tests', 'two tests', {
    'scripts/test-a.sh': '#!/usr/bin/env bash\nbash scripts/test-b.sh || exit 1\ngrep -q VALUE=new3 lua/knob.txt || { echo "FAIL: a"; exit 1; }\n',
    'scripts/test-b.sh': '#!/usr/bin/env bash\ngrep -q VALUE=new3 lua/knob.txt || { echo "FAIL: b"; exit 1; }\n',
    'lua/knob.txt': 'VALUE=new3\n',
  });
  judge(0, {'a.sh': 'discriminates', 'b.sh': 'discriminates'});

  change('rust', 'touch rust and a test', {
    'rust/thing.rs': 'fn main() {}\n', 'lua/knob.txt': 'VALUE=new4\n',
    'scripts/test-existing.sh': 'grep -q VALUE=new4 lua/knob.txt || { echo "FAIL: old"; exit 1; }\n',
  });
  const rust = judge(0, {'existing.sh': 'discriminates'});
  ok(/changes rust\/.*unrevertable/.test(rust.stdout), 'MUST 4: explain why Lua cannot be judged');

  // A consumer needs the verdict tied to these commits AND trees, not a previous run's report.
  change('fix2', 'the fix again', {
    'lua/knob.txt': 'VALUE=new5\n',
    'scripts/test-good.sh': 'grep -q VALUE=new5 lua/knob.txt || { echo "FAIL: the knob is still old"; exit 1; }\n',
  });
  const lines = run(0, ['main', '--json']).stdout.split('\n').filter(l => l.startsWith('{'));
  ok(lines.length === 1, 'expected one JSON report');
  const report = JSON.parse(lines[0]);
  const [base, baseTree, head, headTree] = git('rev-parse', 'main', 'main^{tree}', 'HEAD', 'HEAD^{tree}').trim().split(/\s+/);
  ok(report.base?.ref === 'main' && report.base.sha === base && report.base.tree === baseTree, 'wrong JSON base');
  ok(report.branch?.sha === head && report.branch.tree === headTree, 'wrong JSON branch');
  ok(report.binary === 'none', 'fixture unexpectedly found a binary');
  ok(Array.isArray(report.rows) && report.rows.length === 1 &&
    report.rows[0].test === 'scripts/test-good.sh' && report.rows[0].verdict === 'discriminates',
    'JSON must name the exact test and verdict');

  change('refactor', 'a refactor', {
    'scripts/test-existing.sh': 'echo ok # the refactor moved nothing\n',
    'scripts/test-red.sh': 'echo "FAIL: red on the refactored code"; exit 1\n',
    'docs/missions/reports/fixture.md': 'Refactor-only: the value moves, nothing else changes\n',
  });
  ok(/refactor-only/.test(judge(1, {'existing.sh': 'green', 'red.sh': 'does-not'}).stdout), 'refactor declaration');
  const mixed = judge(76, {}, ['--branches', 'change/refactor,change/fix2', 'main']);
  ok(/refactor-only/i.test(mixed.stdout + mixed.stderr), 'MUST 5: mixed round refused by name');

  change('no-test', 'no test', {'lua/knob.txt': 'VALUE=changed\n'});
  ok(/adds or changes no test/.test(judge(0, {}).stdout), 'explain empty change');
  const bad = judge(76, {}, ['no-such-ref']);
  ok(/refused/.test(bad.stdout + bad.stderr), 'unreadable base refused by name');

  change('rust-only-lua', 'rust plus a lua test', {
    'rust/thing.rs': 'fn main() {}\n', 'scripts/test-lua-only.lua': 'assert(true, "a lua row")\n',
  });
  ok(/nothing was judged/.test(judge(0, {'lua-only.lua': 'unrevertable'}).stdout), 'Lua was not judged');
  change('delete-only', 'delete a test only', {'scripts/test-existing.sh': null});
  ok(/nothing was judged/.test(judge(0, {'existing.sh': 'not-applicable'}).stdout), 'deletion was not judged');

  // MUST 7: the launcher records the home it replaced and puts the new one outside the store.
  change('guarded', 'a guarded row', {
    'lua/knob.txt': 'VALUE=guarded\n',
    'scripts/test-guarded-home.sh': [
      '#!/usr/bin/env bash',
      '# The shape every guarded row has (scripts/lib/scratch-home.lua): the launcher replaced HOME, so the only',
      '# way this row can prove it is not on the operator home is the home the launcher recorded.',
      'real="${WA_HOME_BEFORE_OVERRIDE:-}"',
      'if [ -z "$real" ]; then',
      '  echo "REFUSED: the launcher replaced HOME and did not record the home it replaced"',
      '  exit 2',
      'fi',
      '# ...and the home it hands over may not be inside the operator store (scripts/lib/scratch-home.lua).',
      'case "${WASM_AGENT_HOME:-}" in',
      '  "$real"/.wasm-agent|"$real"/.wasm-agent/*)',
      '    echo "REFUSED: the row home is inside the operator store"',
      '    exit 2 ;;',
      'esac',
      'grep -q VALUE=guarded lua/knob.txt || { echo "FAIL: the knob is still the old value"; exit 1; }',
      '',
    ].join('\n'),
  });
  judge(0, {'guarded-home.sh': 'discriminates'});

  // MUST 8: the host's lua_root_unreadable outranks the general "lua error:" assertion marker.
  change('cannot-load', 'a row that cannot load its subject', {
    'lua/knob.txt': 'VALUE=load\n',
    'scripts/test-cannot-load.sh': `#!/usr/bin/env bash
echo 'lua error: [string "bootstrap"]:1: lua_root_unreadable: scripts/lib/nothing-like-this.lua'
exit 1
`,
  });
  judge(0, {'cannot-load.sh': 'new-symbol'});

  // The other blocker is an unexplained exit. A timeout code alone is a non-judgment.
  change('timeout', 'timeout alone', {'scripts/test-timeout.sh': 'exit 124\n'});
  ok(/nothing was judged/.test(judge(0, {'timeout.sh': 'timeout'}).stdout), 'timeout was not judged');
  change('unknown', 'unmarked failure', {'scripts/test-unknown.sh': 'echo undecided; exit 2\n'});
  const unknown = judge(1, {'unknown.sh': 'unclassified'});
  ok(/exit 2\b/.test(unknown.reasons['unknown.sh']), 'unclassified row names its exit');
  ok(!fs.existsSync(env.WA_PATH_WITNESS), 'MUST 4: launcher ran wa from PATH');

  // The real home is never the fixture.
  ok(env.WASM_AGENT_HOME === home && home !== os.homedir(), 'this check runs against a scratch home');
} finally {
  fs.rmSync(home, {recursive: true, force: true});
}

if (failed > 0) { console.error('test-discriminates: ' + failed + ' of ' + checks + ' checks failed'); process.exit(1); }
console.log('test-discriminates: ' + checks + ' checks ok');
