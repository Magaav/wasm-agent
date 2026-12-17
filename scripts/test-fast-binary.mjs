#!/usr/bin/env node
// Which binary the fast path runs, and whether it says so (11/11).
//
// Measured: `scripts/fast.sh` looked for `wa` on PATH first, and on this node `~/.local/bin/wa` is a
// symlink into the canonical checkout's target dir - so three sessions ran rows against another
// commit's node (whatsapp.log, cli.log, codemode.log), one of them fully green, on a tree whose edits
// were never loaded. The rule this checks is in `scripts/lib/fast-binary.sh`:
//
//   1. the tree's own binary wins over anything on PATH, and the FIRST line of a run names it with its
//      build commit, this tree's commit and a verdict;
//   2. a binary that is not this tree's is refused by name (`stale_binary`, with the command that builds
//      the right one) unless a human named it (`WA_BIN`) or allowed it (`WA_FAST_ALLOW_STALE_BINARY=1`);
//   3. `bash scripts/fast.sh --binary` in this repository really does print that line first, with a
//      verdict - the end-to-end half, so the resolver cannot pass here while the script ignores it.
//
// Run: node scripts/test-fast-binary.mjs
import { execFileSync } from "node:child_process";
import { mkdtempSync, mkdirSync, writeFileSync, chmodSync, rmSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname, basename } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const LIB = join(ROOT, "scripts", "lib", "fast-binary.sh");
let checks = 0;
const failures = [];

function check(condition, what) {
  checks += 1;
  if (!condition) failures.push(what);
  return condition;
}
function run(command, args, options = {}) {
  try {
    const stdout = execFileSync(command, args, {
      encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], ...options,
    });
    return { code: 0, stdout, stderr: "" };
  } catch (error) {
    return { code: error.status ?? 1, stdout: error.stdout ?? "", stderr: error.stderr ?? "" };
  }
}

// A stub node that answers the identity probe like the real binary does: `host.runtime_info()` is one
// JSON object on stdout, then `quickjs=1` when the code-mode assets are embedded.
function stubBinary(path, { commit, sha, codemode = "1", luaTree = null }) {
  mkdirSync(dirname(path), { recursive: true });
  // `luaTree`: what this binary answers to --lua-tree, the way the real one names the tree it verified.
  writeFileSync(path, `#!/bin/sh
${luaTree ? `if [ "$1" = --lua-tree ]; then echo "${luaTree}"; exit 0; fi\n` : ""}printf '{"version":"0.1.0","binary_sha256":"${sha}${"0".repeat(64)}","build_source_commit":"${commit}","build_source_tree":"","build_wave_generation":"","process_id":1,"boot_id":"b","os":"linux","arch":"x86_64"}\\n'
echo "quickjs=${codemode}"
`);
  chmodSync(path, 0o755);
}

// A fixture checkout: a real git repository (the resolver asks it for HEAD) with a stub tree binary.
const scratchRoots = [];
function fixture({ treeCommit = "a".repeat(40), staleTreeBinary = null, treeBinary = true } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "wa-fast-binary-"));
  scratchRoots.push(dir);
  const repo = join(dir, "repo");
  mkdirSync(join(repo, "scripts", "lib"), { recursive: true });
  writeFileSync(join(repo, "scripts", "lib", "fast-binary.sh"), readFileSync(LIB));
  writeFileSync(join(repo, "lua.txt"), "x\n");
  mkdirSync(join(repo, "lua", "core"), { recursive: true });
  writeFileSync(join(repo, "lua", "core", "agent.lua"), "-- fixture\n");
  // THE BUILD SCRIPT THAT DECIDES WHAT IS EMBEDDED. The reuse key derives the embedded roots from this file
  // (scripts/lib/node-binaries.sh, wa_embedded_roots), so a fixture without it fails closed - every path an
  // input - and a fixture WITH it is what lets a scenario name the embedded path that changed.
  mkdirSync(join(repo, "rust", "wa-host"), { recursive: true });
  writeFileSync(join(repo, "rust", "wa-host", "build.rs"),
    "fn generate_embedded() {\n" +
    '    let root = std::path::PathBuf::from(std::env::var_os("CARGO_MANIFEST_DIR").unwrap());\n' +
    '    let _a = root.join("lua/core");\n' +
    '    let _b = root.join("lua/vendor");\n' +
    '}\n');
  // ...and the one library that owns the digest both the fast path and the release path compare.
  writeFileSync(join(repo, "scripts", "lib", "node-binaries.sh"), readFileSync(join(dirname(LIB), "node-binaries.sh")));
  // ...and the one stager: a plan that keeps a binary across a Lua-only change asks it which files a staged tree carries.
  writeFileSync(join(repo, "scripts", "lib", "lua-tree.sh"), readFileSync(join(dirname(LIB), "lua-tree.sh")));
  run("git", ["init", "-q", repo]);
  run("git", ["-C", repo, "config", "user.email", "fixture@example.invalid"]);
  run("git", ["-C", repo, "config", "user.name", "fixture"]);
  run("git", ["-C", repo, "add", "-A"]);
  run("git", ["-C", repo, "commit", "-qm", "fixture"]);
  const head = run("git", ["-C", repo, "rev-parse", "HEAD"]).stdout.trim();
  // The tree currently under test is `head`; `treeCommit` is what a binary claims to be built from.
  if (treeBinary) {
    stubBinary(join(repo, "rust", "target", "release", "wa"), { commit: staleTreeBinary ?? treeCommit, sha: "b" });
  }
  // An installed node on PATH, built from another commit - exactly the node's ~/.local/bin/wa shape.
  stubBinary(join(dir, "installed", "wa"), { commit: "c".repeat(40), sha: "c" });
  return { dir, repo, head };
}

// The resolver, driven the way fast.sh drives it.
function plan(repo, extraEnv = {}) {
  const script = `set -u
ROOT=${JSON.stringify(repo)}
. "$ROOT/scripts/lib/fast-binary.sh"
fast_binary_plan
fast_binary_banner
printf 'ACTION=%s\\nSOURCE=%s\\nVERDICT=%s\\nWHY=%s\\nBIN=%s\\n' "$FAST_BIN_ACTION" "$FAST_BIN_SOURCE" "$FAST_BIN_VERDICT" "$FAST_BIN_WHY" "$FAST_BIN"
if [ "$FAST_BIN_ACTION" = refuse ]; then fast_binary_refuse; fi
`;
  const result = run("bash", ["-c", script], {
    env: {
      ...process.env,
      // A chosen binary is authoritative by design (`fast_binary_plan`: an explicit WA_BIN is always
      // `use`), so a scenario that is not about choosing one must not inherit the caller's: running
      // this row from a shell that sets WA_BIN - which is how the landers run `scripts/fast.sh`, and
      // what fast.sh's own docs recommend on a machine that cannot build - turned every `refused`
      // expectation into `use` (measured 11/11). Scenario 4 passes WA_BIN back in explicitly.
      WA_BIN: "",
      // ...and the same rule for the build directory: a caller that exports CARGO_TARGET_DIR has named a
      // directory for THIS checkout, and every scenario here builds its own fixture tree with a stub
      // binary stamped at the fixture's commit. Inherited, the resolver looks in the caller's directory
      // first (fast-binary.sh: "a caller that names CARGO_TARGET_DIR keeps it"), finds a binary built
      // from another tree and refuses - 9 of 28 checks failed on avell 18/11 for a row that was green
      // the moment the variable was unset. Scenario 7 passes one back in explicitly, so the behaviour
      // itself stays covered.
      CARGO_TARGET_DIR: "",
      PATH: extraEnv.PATH ?? process.env.PATH,
      WA_FAST_SKIP_BUILD: "1",
      ...extraEnv,
    },
  });
  const field = (name) => (result.stdout.match(new RegExp(`^${name}=(.*)$`, "m")) ?? [])[1] ?? "";
  return {
    code: result.code, stdout: result.stdout, stderr: result.stderr,
    action: field("ACTION"), source: field("SOURCE"), verdict: field("VERDICT"),
    why: field("WHY"), bin: field("BIN"),
    banner: result.stdout.split("\n")[0] ?? "",
  };
}

try {
  // 1. The tree's binary wins, and the first line names it and the verdict.
  {
    const { dir, repo, head } = fixture({ treeBinary: false });
    // The stub claims the tree's own commit, so the verdict must be `fresh`.
    stubBinary(join(repo, "rust", "target", "release", "wa"), { commit: head, sha: "b" });
    const result = plan(repo, { PATH: `${join(dir, "installed")}:${process.env.PATH}` });
    check(result.action === "use", `a fresh tree binary is used, got action=${result.action} (${result.why})`);
    check(result.source === "tree", `the tree's binary is preferred over the PATH one, got source=${result.source}`);
    check(result.verdict === "fresh", `a binary built from this commit is fresh, got ${result.verdict}`);
    check(result.bin === join(repo, "rust", "target", "release", "wa"),
      `the chosen binary is the tree's, got ${result.bin}`);
    check(/^fast: binary .*\(build [0-9a-f]{12}, tree [0-9a-f]{12}, fresh: /.test(result.banner),
      `the first line names the binary, its build, the tree and the verdict: ${result.banner}`);
    check(result.banner.includes(join(repo, "rust", "target", "release", "wa")),
      "the first line names the path that will run");
  }

  // 1b. A binary stamped with this commit, in a tree that is NOT this commit any more: stale.
  //
  // Measured 13/11 on wa-desktop: HEAD 3f538a90, three files edited and uncommitted, and the banner said
  // `fresh: built from this tree` for the binary built BEFORE the edits - a green run against code the
  // branch did not contain. The stamp can only say "built from this commit"; the tree has to be that
  // commit for the two to mean the same thing.
  {
    const { dir, repo, head } = fixture({ treeBinary: false });
    stubBinary(join(repo, "rust", "target", "release", "wa"), { commit: head, sha: "b" });
    writeFileSync(join(repo, "lua", "core", "agent.lua"), "-- edited but not committed\n");
    const result = plan(repo, { PATH: `${join(dir, "installed")}:${process.env.PATH}` });
    check(result.verdict === "stale",
      `a binary stamped with HEAD in a dirty tree is stale, got ${result.verdict} (${result.why})`);
    check(result.action === "refuse",
      `and it is refused rather than used, got action=${result.action}`);
    check(/uncommitted/.test(result.why), `the reason names the uncommitted work: ${result.why}`);
    check(/lua\/core\/agent\.lua|agent\.lua/.test(result.why),
      `and names a file it saw: ${result.why}`);
  }

  // 2. A tree binary from another commit is stale: refused by name, with the command that fixes it.
  {
    const { repo } = fixture({ staleTreeBinary: "d".repeat(40) });
    const result = plan(repo);
    check(result.verdict === "stale", `a binary from another commit is stale, got ${result.verdict}`);
    check(result.action === "refuse", `with the build forbidden it refuses, got action=${result.action}`);
    check(result.code === 2, `the refusal exits 2 (a tree verdict, not the machine), got ${result.code}`);
    check(result.stderr.includes("stale_binary"), `the refusal is named stale_binary: ${result.stderr.slice(0, 200)}`);
    check(result.stderr.includes("cargo build --release"), "the refusal prints the command that builds the right binary");
    check(result.stderr.includes("WA_BIN="), "the refusal names WA_BIN as the way to choose a binary on purpose");
  }

  // 2b. A binary from an EARLIER commit whose inputs are NOT the tree's is not reused - and the reason names
  //     the input that decided it. (30/11 excluded lua/ from the key: a one-line Lua ship spent 183 s
  //     rebuilding a binary "no row needed". 03/12 on main bffc94ff the other half of that trade showed up:
  //     health reused the b99133fb binary for a Lua-only landing and the first row that reads the EMBEDDED
  //     Lua graded the previous commit. The rebuild costs seconds now - measured on avell, warm target, Lua
  //     content changed in place: 3 s - so the embedded tree is an input, full stop.)
  {
    const { repo } = fixture({ treeBinary: false });
    const built = run("git", ["-C", repo, "rev-parse", "HEAD"]).stdout.trim();
    stubBinary(join(repo, "rust", "target", "release", "wa"), { commit: built, sha: "b" });
    writeFileSync(join(repo, "lua", "core", "agent.lua"), "-- a Lua change\n");
    run("git", ["-C", repo, "commit", "-qam", "lua only"]);
    // The binary is at HEAD now only in stamp; HEAD moved, so rebuild the stub against the old commit.
    stubBinary(join(repo, "rust", "target", "release", "wa"), { commit: built, sha: "b" });
    const lua = plan(repo);
    // 07/12, the third answer: the binary is KEPT, and the Lua it would embed is staged beside it and verified by
    // the binary itself - neither reused blind (30/11) nor paid for with a build (03/12: 144-211 s on a new branch).
    check(lua.verdict === "staged" && lua.action === "stage",
      `a Lua-only change since the build is STAGED beside the kept binary, got ${lua.verdict}/${lua.action} (${lua.why})`);
    check(/COMPILED inputs/.test(lua.why) && /staged beside it and verified by the binary/.test(lua.why) && /\b1 Lua file/.test(lua.why),
      `and the banner says the Lua is staged and verified, not compiled in, and how many files: ${lua.why}`);
    // A change the binary neither compiles nor embeds, on top of it, changes nothing about that answer.
    writeFileSync(join(repo, "docs-only.md"), "notes\n");
    run("git", ["-C", repo, "add", "docs-only.md"]); run("git", ["-C", repo, "commit", "-qm", "docs"]);
    const docs = plan(repo, { WA_FAST_SKIP_BUILD: "1" });
    check(docs.verdict === "staged" && docs.action === "stage",
      `a docs change on top of the Lua change is still staged, and staging is not a build: ${docs.verdict}/${docs.action}`);
    // FAIL CLOSED 1: a module the diff DELETED. The staged tree no longer carries it, and the binary would still
    // find its compiled-in copy - so only a build is this tree.
    writeFileSync(join(repo, "lua", "core", "extra.lua"), "-- a second module\n");
    run("git", ["-C", repo, "add", "lua/core/extra.lua"]); run("git", ["-C", repo, "commit", "-qm", "add a module"]);
    const withExtra = run("git", ["-C", repo, "rev-parse", "HEAD"]).stdout.trim();
    stubBinary(join(repo, "rust", "target", "release", "wa"), { commit: withExtra, sha: "b" });
    run("git", ["-C", repo, "rm", "-q", "lua/core/extra.lua"]); run("git", ["-C", repo, "commit", "-qm", "delete a module"]);
    const deleted = plan(repo);
    check(deleted.verdict === "stale" && deleted.action === "refuse",
      `a DELETED embedded module is not staged around, got ${deleted.verdict}/${deleted.action} (${deleted.why})`);
    check(deleted.why.includes("lua/core/extra.lua") && /embedded/.test(deleted.why),
      `and the reason names the embedded input that changed: ${deleted.why}`);
    // FAIL CLOSED 2: a compiled input beside the Lua change. Nothing is staged around a different program.
    const beforeRust = run("git", ["-C", repo, "rev-parse", "HEAD"]).stdout.trim();
    stubBinary(join(repo, "rust", "target", "release", "wa"), { commit: beforeRust, sha: "b" });
    writeFileSync(join(repo, "lua", "core", "agent.lua"), "-- Lua and Rust together\n");
    writeFileSync(join(repo, "rust", "wa-host", "extra.rs"), "// a compiled input\n");
    run("git", ["-C", repo, "add", "-A"]); run("git", ["-C", repo, "commit", "-qm", "lua and rust"]);
    const both = plan(repo);
    check(both.verdict === "stale" && both.action === "refuse",
      `a compiled input beside the Lua change is a different program, got ${both.verdict}/${both.action} (${both.why})`);
    // FAIL CLOSED 3: uncommitted Lua. The staged tree would be the edits, the commit graded would not.
    stubBinary(join(repo, "rust", "target", "release", "wa"), { commit: beforeRust, sha: "b" });
    run("git", ["-C", repo, "reset", "-q", "--hard", beforeRust]);
    writeFileSync(join(repo, "lua", "core", "agent.lua"), "-- committed\n"); run("git", ["-C", repo, "commit", "-qam", "lua"]);
    writeFileSync(join(repo, "lua", "core", "agent.lua"), "-- edited, not committed\n");
    const dirtyLua = plan(repo);
    check(dirtyLua.verdict === "stale" && dirtyLua.action === "refuse",
      `uncommitted Lua is never staged, got ${dirtyLua.verdict}/${dirtyLua.action} (${dirtyLua.why})`);
  }

  // 2c. The control: a build whose inputs ARE the tree's is reused, across commits.
  {
    const { repo } = fixture({ treeBinary: false });
    const built = run("git", ["-C", repo, "rev-parse", "HEAD"]).stdout.trim();
    stubBinary(join(repo, "rust", "target", "release", "wa"), { commit: built, sha: "b" });
    writeFileSync(join(repo, "scripts", "unrelated.sh"), "echo x\n");
    run("git", ["-C", repo, "add", "scripts/unrelated.sh"]); run("git", ["-C", repo, "commit", "-qm", "scripts"]);
    const same = plan(repo);
    check(same.verdict === "fresh" && same.action === "use",
      `a build of the same inputs is reused, got ${same.verdict}/${same.action} (${same.why})`);
    check(/COMPILED AND EMBEDDED inputs/.test(same.why),
      `and the banner says the key covers both halves: ${same.why}`);
  }

  // 2d. THE NESTED SHAPE (07/12): a run that staged hands its rows the binary BY NAME and the tree by WA_LUA_TREE.
  //     A row that resolves again must reach the run's own answer - from what the BINARY says about the tree,
  //     never from the name alone. Measured on this branch's first proof: 2 of 251 checks red, both this.
  {
    const { dir, repo } = fixture({ treeBinary: false });
    const built = run("git", ["-C", repo, "rev-parse", "HEAD"]).stdout.trim();
    writeFileSync(join(repo, "lua", "core", "agent.lua"), "-- a Lua change\n");
    run("git", ["-C", repo, "commit", "-qam", "lua only"]);
    const short = run("git", ["-C", repo, "rev-parse", "--short", "HEAD"]).stdout.trim();
    const named = join(dir, "pinned", "wa");
    const staged = join(dir, "staged", "lua-core");
    mkdirSync(staged, { recursive: true });
    writeFileSync(join(staged, "manifest.txt"), `capabilities ${"a".repeat(64)}\ncommit ${short}\n`);
    stubBinary(named, { commit: built, sha: "b", luaTree: `installed lua tree: commit ${short} (1 files) at ${staged}` });
    const nested = plan(repo, { WA_BIN: named, WA_LUA_TREE: staged });
    check(nested.verdict === "explicit" && nested.action === "use",
      `a named binary with this tree's Lua staged and verified is used, got ${nested.verdict}/${nested.action} (${nested.why})`);
    check(/staged at/.test(nested.why) && /verified by the binary/.test(nested.why),
      `and the banner says where the tree is and who verified it: ${nested.why}`);
    const bare = plan(repo, { WA_BIN: named, WA_LUA_TREE: "" });
    check(bare.verdict === "not_this_tree" && bare.action === "refuse",
      `the same name with no staged tree is refused as before, got ${bare.verdict}/${bare.action}`);
    stubBinary(named, { commit: built, sha: "b", luaTree: "compiled-in lua core (hash mismatch lua/core/agent.lua)" });
    const unverified = plan(repo, { WA_BIN: named, WA_LUA_TREE: staged });
    check(unverified.verdict === "not_this_tree" && unverified.action === "refuse",
      `a staged tree the binary does NOT verify is refused, got ${unverified.verdict}/${unverified.action}`);
    stubBinary(named, { commit: built, sha: "b", luaTree: `installed lua tree: commit 0000000 (1 files) at ${staged}` });
    const other = plan(repo, { WA_BIN: named, WA_LUA_TREE: staged });
    check(other.verdict === "not_this_tree" && other.action === "refuse",
      `a staged tree of ANOTHER commit is refused, got ${other.verdict}/${other.action}`);
  }

  // 3. No tree binary at all: the installed one is not silently used; it is refused, not chosen.
  {
    const { dir, repo } = fixture({ treeBinary: false });
    const result = plan(repo, { PATH: `${join(dir, "installed")}:${process.env.PATH}` });
    check(result.source === "installed", `the installed binary is found, got source=${result.source}`);
    check(result.verdict === "stale", `an installed binary from another commit is stale, got ${result.verdict}`);
    check(result.action === "refuse", `it is refused rather than run silently, got action=${result.action}`);
    check(result.bin.includes("installed"), `the refusal names the binary it refused: ${result.bin}`);
  }

  // 4. An explicit WA_BIN is honoured, and SAID, when the binary is this tree's build.
  {
    const { dir, repo, head } = fixture({ treeBinary: false });
    const chosen = join(dir, "installed", "wa");
    stubBinary(chosen, { commit: head, sha: "c" });
    const result = plan(repo, { WA_BIN: chosen, PATH: `${join(dir, "installed")}:${process.env.PATH}` });
    check(result.action === "use", `WA_BIN of this tree is used, got action=${result.action} (${result.why})`);
    check(result.source === "explicit", `the source says it was named, got ${result.source}`);
    check(result.banner.includes("named by WA_BIN"), `the first line says a human named it: ${result.banner}`);
  }

  // 4b. An explicit WA_BIN that is NOT this tree's is refused BY NAME before a row runs - never measured.
  //     (MEASURED 03/12: `WA_BIN` short-circuited every verdict, so a run that believed it was grading a tree
  //     could measure a binary built from another commit, embedded Lua included.)
  {
    const { dir, repo } = fixture({ treeBinary: false });
    const old = run("git", ["-C", repo, "rev-parse", "HEAD"]).stdout.trim();
    writeFileSync(join(repo, "lua", "core", "agent.lua"), "-- a Lua change\n");
    run("git", ["-C", repo, "commit", "-qam", "lua only"]);
    const chosen = join(dir, "installed", "wa");
    stubBinary(chosen, { commit: old, sha: "c" });
    const result = plan(repo, { WA_BIN: chosen });
    check(result.verdict === "not_this_tree", `an alien WA_BIN is not_this_tree, got ${result.verdict}`);
    check(result.action === "refuse", `and it is refused, got action=${result.action}`);
    check(result.code === 2, `with exit 2 (a tree verdict), got ${result.code}`);
    check(result.stderr.includes("binary_not_this_tree"),
      `and the refusal has its own name: ${result.stderr.slice(0, 200)}`);
    check(result.stderr.includes("lua/core/agent.lua") || /inputs are not this tree's/.test(result.why),
      `and names what makes it another tree: ${result.why}`);
  }

  // 4c. A WA_BIN whose build commit this repository cannot place cannot be shown to be this tree's either.
  {
    const { dir, repo } = fixture({ treeBinary: false });
    const chosen = join(dir, "installed", "wa");
    stubBinary(chosen, { commit: "f".repeat(40), sha: "c" });
    const result = plan(repo, { WA_BIN: chosen });
    check(result.verdict === "not_this_tree" && result.action === "refuse",
      `an unplaceable build is refused by name, got ${result.verdict}/${result.action}`);
    check(/cannot place/.test(result.why), `and says why: ${result.why}`);
  }

  // 4d. The documented human escape still exists: it is printed, not silent.
  {
    const { dir, repo } = fixture({ treeBinary: false });
    const chosen = join(dir, "installed", "wa");
    stubBinary(chosen, { commit: "e".repeat(40), sha: "c" });
    const result = plan(repo, { WA_BIN: chosen, WA_FAST_ALLOW_STALE_BINARY: "1" });
    check(result.action === "use" && result.banner.includes("WA_FAST_ALLOW_STALE_BINARY=1"),
      `WA_FAST_ALLOW_STALE_BINARY=1 still uses it, said out loud: ${result.banner}`);
  }

  // 5. An explicit override for a machine that cannot build: used, and said out loud as stale.
  {
    const { repo } = fixture({ staleTreeBinary: "e".repeat(40) });
    const result = plan(repo, { WA_FAST_SKIP_BUILD: "", WA_FAST_ALLOW_STALE_BINARY: "1" });
    check(result.action === "use", `the documented override uses it, got action=${result.action}`);
    check(result.banner.includes("stale") && result.banner.includes("WA_FAST_ALLOW_STALE_BINARY=1"),
      `the override is printed, not silent: ${result.banner}`);
  }

  // 7. A caller that names CARGO_TARGET_DIR keeps it - the rule scenarios 1-5 must not exercise by
  // accident. That directory is where the tree's build lands, so the binary inside it is the tree's own
  // and is judged by its stamp like any other.
  {
    const { repo, head } = fixture({ treeBinary: false });
    const named = join(repo, "..", "named-" + basename(repo));
    stubBinary(join(named, "release", "wa"), { commit: head, sha: "n" });
    const result = plan(repo, { CARGO_TARGET_DIR: named });
    check(result.action === "use", `a named target directory is used, got action=${result.action} (${result.why})`);
    check(result.source === "tree", `and the binary in it is the tree's, got source=${result.source}`);
    check(result.verdict === "fresh", `judged by its stamp, got ${result.verdict} (${result.why})`);
    check(result.bin === join(named, "release", "wa"), `the named directory's binary runs, got ${result.bin}`);
  }

  // 8. MAIN'S KEPT BUILD (golden path 12/12, scripts/lib/main-build.sh). A fresh worktree has no binary of its own and
  //    the installed one is another commit's: it used to build. Health keeps main's binary by commit; when that commit
  //    is an ancestor and its compiled inputs are this tree's, the plan uses it - same verdicts, no cargo.
  {
    const { dir, repo } = fixture({ treeBinary: false });
    writeFileSync(join(repo, "scripts", "lib", "main-build.sh"), readFileSync(join(dirname(LIB), "main-build.sh")));
    run("git", ["-C", repo, "add", "-A"]);
    run("git", ["-C", repo, "commit", "-qm", "main"]);
    const mainCommit = run("git", ["-C", repo, "rev-parse", "HEAD"]).stdout.trim();
    const home = join(dir, "home");
    const keptCompanion = (c, name) => { writeFileSync(join(home, ".wasm-agent", "main-kept", c, name), "#!/bin/sh\n"); chmodSync(join(home, ".wasm-agent", "main-kept", c, name), 0o755); };
    const keptTerm = (c) => { keptCompanion(c, "wa-term"); keptCompanion(c, "wa-operations-supervisor"); };
    stubBinary(join(home, ".wasm-agent", "main-kept", mainCommit, "wa"), { commit: mainCommit, sha: "e" });
    keptTerm(mainCommit);
    // The branch: a change the binary neither compiles nor embeds.
    writeFileSync(join(repo, "scripts", "branch-note.sh"), "echo branch\n");
    run("git", ["-C", repo, "add", "-A"]);
    run("git", ["-C", repo, "commit", "-qm", "branch"]);
    const env = { PATH: `${join(dir, "installed")}:${process.env.PATH}`, WASM_AGENT_HOME: home, WA_FAST_SKIP_BUILD: "" };
    const result = plan(repo, env);
    check(result.source === "main-kept", `a tree with no binary reuses main's kept build, got source=${result.source} (${result.why})`);
    check(result.action === "use" && result.verdict === "fresh", `judged fresh by its stamp and used, got ${result.action}/${result.verdict}`);
    check(result.bin === join(home, ".wasm-agent", "main-kept", mainCommit, "wa"), `the kept binary runs, got ${result.bin}`);
    check(/main's kept build/.test(result.why), `the banner says it is main's kept build: ${result.why}`);
    // The pair: a kept wa with no wa-term beside it is never used (every chat row draws through it).
    rmSync(join(home, ".wasm-agent", "main-kept", mainCommit, "wa-term"), { force: true });
    const noTerm = plan(repo, env);
    check(noTerm.source !== "main-kept", `a kept wa without its wa-term is not used, got source=${noTerm.source}`);
    keptTerm(mainCommit);
    // Nor without its operations supervisor: every host.exec runs through it (13/12, operations_supervisor_missing
    // at the land door under a prove's PATH).
    rmSync(join(home, ".wasm-agent", "main-kept", mainCommit, "wa-operations-supervisor"), { force: true });
    const noSupervisor = plan(repo, env);
    check(noSupervisor.source !== "main-kept", `a kept wa without its wa-operations-supervisor is not used, got source=${noSupervisor.source}`);
    keptTerm(mainCommit);
    // A stray directory in the store (a cargo target) is never read as a kept build.
    mkdirSync(join(home, ".wasm-agent", "main-kept", "release"), { recursive: true });
    // Turned off, the plan is the old one.
    const off = plan(repo, { ...env, WA_MAIN_BUILD_REUSE: "0" });
    check(off.source !== "main-kept", `WA_MAIN_BUILD_REUSE=0 never reaches the kept build, got source=${off.source}`);
    // A kept commit that is not this tree's ancestor is never used.
    const other = "f".repeat(40);
    rmSync(join(home, ".wasm-agent", "main-kept", mainCommit), { recursive: true, force: true });
    stubBinary(join(home, ".wasm-agent", "main-kept", other, "wa"), { commit: other, sha: "f" });
    keptTerm(other);
    const notAncestor = plan(repo, env);
    check(notAncestor.source !== "main-kept", `a kept build of a commit this tree does not contain is not used, got source=${notAncestor.source}`);
    // A named binary is never replaced by the kept one, even when it is refused.
    stubBinary(join(home, ".wasm-agent", "main-kept", mainCommit, "wa"), { commit: mainCommit, sha: "e" });
    const named = plan(repo, { ...env, WA_BIN: join(dir, "installed", "wa") });
    check(named.source === "explicit", `an explicit WA_BIN keeps its own verdict, got source=${named.source}`);
  }

  // 12. AN UNSTAMPED BINARY IS NEVER FRESH, and every cargo build or test fast.sh runs carries the stamp
  // (docs/missions/factory-boring.md item 12, measured 13-14/12: fast.sh's cargo test rows relinked release/wa
  // unstamped after the run's stamped build, its mtime then called it fresh, and --again graded a binary from no tree).
  {
    const { repo, head } = fixture({ treeCommit: "" });
    const result = plan(repo, { WA_MAIN_BUILD_REUSE: "0" });
    check(result.verdict === "stale", `an unstamped tree binary newer than every source is not fresh, got ${result.verdict} (${result.why})`);
    check(result.action !== "use", `an unstamped binary is not used, got ${result.action}`);
    check(/unstamped build/.test(result.why), `the banner says why: ${result.why}`);
    const stamped = run("bash", ["-c", `ROOT=${JSON.stringify(repo)}; . "$ROOT/scripts/lib/fast-binary.sh"; FAST_BIN_SHARED=no fast_binary_stamped env`]);
    const tree = run("git", ["-C", repo, "rev-parse", "HEAD^{tree}"]).stdout.trim();
    check(stamped.stdout.includes(`WA_BUILD_SOURCE_COMMIT=${head}\n`), `fast_binary_stamped hands the command this tree's commit`);
    check(stamped.stdout.includes(`WA_BUILD_SOURCE_TREE=${tree}\n`), `fast_binary_stamped hands the command this tree's tree`);
    check(stamped.stdout.includes("WA_BUILD_SOURCE_SHARED=no\n"), `fast_binary_stamped hands the command the shared verdict of the run's build`);
    const unstampedCargo = readFileSync(join(ROOT, "scripts", "fast.sh"), "utf8").split("\n")
      .map((line, index) => [index + 1, line])
      .filter(([, line]) => !/^\s*#/.test(line) && line.includes('CARGO_TARGET_DIR="${fast_build_target')
        && / cargo (build|test) /.test(line) && !line.includes("fast_binary_stamped"));
    check(unstampedCargo.length === 0, `every cargo build/test of fast.sh in the run's target dir goes through fast_binary_stamped: ${unstampedCargo.map(([n]) => `scripts/fast.sh:${n}`).join(", ")}`);
  }

  // Exercise the real refusal with a fixture resolver. No Cargo, shared build directory or remote.
  {
    const { repo, dir } = fixture();
    writeFileSync(join(repo, "scripts", "lib", "build-target.sh"),
      'wa_build_run() { echo "$BUILD_ERROR" >&2; return 101; }\n');
    const refuse = (error) => run("bash", ["-c", `
      ROOT=$PWD
      . scripts/lib/fast-binary.sh
      cargo() { return 99; }
      FAST_BIN_WHY=stale
      fast_binary_build || fast_binary_refuse
    `], { cwd: repo, env: { ...process.env, TMPDIR: dir, CARGO_TARGET_DIR: dir, BUILD_ERROR: error } });
    const fetch = "cargo fetch --locked --manifest-path rust/Cargo.toml";
    const missing = refuse([
      "error: no matching package named `ml-kem` found",
      "location searched: crates.io index",
      "required by package `wa-vault v0.1.0 (/fixture/rust/wa-vault)`",
      "As a reminder, you're using offline mode (--offline) which can sometimes cause surprising resolution failures.",
    ].join("\n"));
    check(missing.code === 2 && missing.stdout.includes("fast: build log "), "offline failure retains the log and exit 2");
    const first = missing.stderr.split("\n")[0];
    check(first.includes("stale_binary") && first.includes("ml-kem") && first.includes("wa-vault") && first.includes(fetch),
      `the factory sees the dependency, requester and locked recovery on one line: ${first}`);
    const download = refuse("error: failed to download `hermit-abi v0.5.0`\n\nCaused by:\n  attempting to make an HTTP request, but --offline was specified");
    check(download.stderr.includes("hermit-abi") && download.stderr.includes(fetch), "an uncached archive has the same recovery");
    const other = refuse("error: could not compile wa-host");
    check(other.stderr.includes("cargo build failed: error: could not compile wa-host") && !other.stderr.includes(fetch),
      "an unrelated compiler failure retains its diagnostic without fetch advice");
  }

  // 6. End to end: the real script's first line is the resolution, and it carries a verdict.
  {
    const result = run("bash", [join(ROOT, "scripts", "fast.sh"), "--binary"]);
    const first = result.stdout.split("\n")[0] ?? "";
    check(result.code === 0, `fast.sh --binary exits 0, got ${result.code}`);
    check(/^fast: binary \S+ \(build .*, tree [^,]+, (fresh|staged|stale|unknown|explicit)[:,]/.test(first),
      `fast.sh's first line is the resolution: ${first}`);
    check(/\b(tree|build|named by WA_BIN)\b/.test(first), `the line says which commit and why: ${first}`);
  }
} finally {
  for (const dir of scratchRoots) rmSync(dir, { recursive: true, force: true });
}

if (failures.length > 0) {
  console.error(`fast binary: ${failures.length} of ${checks} checks failed`);
  for (const failure of failures) console.error(`  - ${failure}`);
  process.exit(1);
}
console.log(`fast binary: ${checks} checks`);
