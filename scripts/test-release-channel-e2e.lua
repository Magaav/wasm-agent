-- `wa factory release` -- THE CHANNEL STEP, END TO END, over the scripts and the build it really runs.
--
-- WHY (Fable, 23/11). Every earlier row replaced one half of this step with a stand-in:
-- scripts/test-land-linux.lua ran the REAL step (`impl.linux`) against a fixture publisher, and
-- scripts/test-linux-channel.sh ran the REAL publisher against a fixture builder. So
-- `scripts/release-linux.sh` - the part that builds the bytes and stages the bundle FROM them - had never run
-- inside a test, and release F's public channel died on its first real run
-- (release-20261123T082627Z-3fc25b76): the build wrote `wa` into the node's one build root
-- (docs/ONEROOT.md), the bundle step looked for it in `rust/target/<triple>/release/wa`, and the step answered
-- "no built binary at ...". Its receipt named the binary the whole time. The channel was published by hand that
-- day, so nothing had ever exercised the join.
--
-- WHAT RUNS HERE, and what does not:
--   real: the step (lua/core/land.lua impl.linux), scripts/publish-linux-channel.sh,
--         scripts/release-linux.sh, scripts/publish-windows.sh (build-only cache hit),
--         scripts/stage-windows-client.py, scripts/lib/build-receipt.mjs, scripts/lib/cargo-executable.mjs,
--         scripts/check-linux-channel-fresh.sh, the signature (a SCRATCH wa-vault, scripts/lib/
--         test-release-vault.sh, never the operator's) and its verification against the tree's trusted keys,
--         the git history and its remotes, the JSON index, and the commit the step pushes (index entry +
--         version bump);
--   stand-ins: the build itself (`node scripts/codemode-build.mjs build`), which compiles the node for two
--         triples - the stand-in writes a receipt of the real shape and a real executable at the path that
--         receipt names, OUTSIDE the checkout, where the real onebuild build puts it; `cargo` (which answers
--         the sentinel build with the `compiler-artifact` message naming its executable); `gh`
--         (scripts/lib/fake-gh.sh); and the TOOLCHAIN precondition (scripts/lib/build-requirements.sh), which
--         stats a rustup toolchain this fixture home does not have and is not the subject of this row.
--         The Windows candidate is seeded in the scratch build cache; Docker and remote SSH are forbidden.
--   The scratch HOME and the stand-ins' PATH are scripts/test-release-channel-e2e.sh's, which refuses to run
--   on the operator's home.
--
--   bash scripts/test-release-channel-e2e.sh      (this row needs that wrapper's environment)
local why_home = dofile("scripts/lib/scratch-home.lua").guard("test-release-channel-e2e.lua")
if why_home then print("REFUSED " .. why_home); os.exit(2) end

local R = dofile("scripts/lib/land-row.lua")
local land, repo, ok, eq, contains, must, setup_fixture = R.land, R.repo, R.ok, R.eq, R.contains, R.must, R.setup_fixture
local read_file, write_file, tree_root, json, behaviour = R.read_file, R.write_file, R.tree_root, R.json, R.behaviour
local shell = R.shell

R.start_vault()

-- ------------------------------------------------------------------ the stand-ins, IN THE ROW
-- ROUND 1 OF THE GATE (23/11): this row was red when the LANDING ran it - "the branch's own tests are red:
-- scripts/test-release-channel-e2e.lua" - and green by hand, because the hand ran
-- scripts/test-release-channel-e2e.sh, which put the stand-ins on PATH, while the landing runs a branch's own
-- row as `WA_SCRIPT=<row> wa` with no wrapper at all. A row that depends on the shell that ran it is not a row.
-- So the row creates what it needs itself, and every command the STEP runs goes through land.exec, which carries
-- that PATH and those variables into the publisher and the builder it starts.
local home = host.paths().home
local stub_dir = home .. "/e2e"
local stub_bin = stub_dir .. "/bin"
local gh_state = stub_dir .. "/gh"
local build_root = home .. "/.wasm-agent/build/target"
local cargo_dir = stub_dir .. "/cargo-target"
-- THE REAL NODE, NOT A SHIM THAT WANTS TO INSTALL ITSELF. Measured 28/11 on this node: `command -v node` is
-- ~/.local/share/mise/shims/node, and this row runs the step under a SCRATCH HOME - so the shim looked for a node in
-- the scratch mise data dir, found none, said "mise by @jdx - installing 1 tool", and the build died offline while
-- reporting only build_failed. A shim is a launcher, not the tool. Asking mise (`mise which node`) was tried first and
-- was NOT enough: the value this row captured was still the shim. So the tool is found the way a shell would find it,
-- skipping the directories that hold launchers: the first executable on PATH outside a mise shim/command-wrapper dir.
local function real_tool(name)
  local found = must("command -v " .. name)
  local script = [[
set -f
for d in $(printf %s "$PATH" | tr : " "); do
  case "$d" in *mise/shims*|*mise/command-wrappers*) continue ;; esac
  [ -x "$d/@NAME@" ] && { printf %s "$d/@NAME@"; exit 0; }
done
exit 1
]]
  local scan = must((script:gsub("@NAME@", name)))
  if scan ~= "" then return scan end
  return found
end
local real_node = real_tool("node")
must("rm -rf '" .. stub_dir .. "' && mkdir -p '" .. stub_bin .. "' '" .. gh_state .. "' '" .. build_root .. "' '" .. cargo_dir .. "'",
  "the row's stand-in directory")
-- THE FAKE GITHUB is the shared one (scripts/lib/fake-gh.sh): one fake, judged by two rows.
must(". '" .. tree_root .. "/scripts/lib/fake-gh.sh' && wa_fake_gh_install '" .. stub_bin .. "'", "the fake GitHub")
-- THE BUILD STAND-IN. `node scripts/codemode-build.mjs build <tree> --target <triple>` is the ONE call this row
-- answers itself: the real shipping build compiles the whole node for two triples. The stand-in writes a
-- RECEIPT of the real shape and a real executable at the path that receipt names - which is the point of the
-- row, because the real build writes into the node's one build root (docs/ONEROOT.md), NOT into rust/target.
-- Every other `node` call (the receipt reader, the index writer) is passed to the real node.
write_file(stub_bin .. "/node", [[#!/usr/bin/env bash
set -uo pipefail
case "${1:-}" in
  */codemode-build.mjs)
    action=${2:-}; root=${3:-}; [ "$#" -ge 3 ] && shift 3
    target=; while [ "$#" -gt 0 ]; do case "$1" in --target) target=${2:-}; shift 2 ;; *) shift ;; esac; done
    [ "$action" = build ] || { printf 'stand-in: codemode-build.mjs only answers build\n' >&2; exit 1; }
    [ "${WA_FAKE_BUILD_FAIL:-0}" = 1 ] && { printf 'stand-in: the build refused\n' >&2; exit 9; }
    sha=$(git -C "$root" rev-parse HEAD) || exit 1
    tree=$(git -C "$root" rev-parse 'HEAD^{tree}') || exit 1
    sha=${WA_FAKE_BUILD_COMMIT:-$sha}; tree=${WA_FAKE_BUILD_TREE:-$tree}
    dir="$WA_FAKE_BUILD_ROOT/tree-0123456789ab"; [ -n "$target" ] && dir="$dir/$target"
    mkdir -p "$dir/release"
    bin="$dir/release/wa"
    body="#!/bin/sh
# the fixture wa, built from $sha
[ \"\$1\" = --version ] && { echo \"wa 0.1.0 (${sha:0:8})\"; exit 0; }
exit 0"
    printf '%s\n' "$body" > "$bin" || exit 1
    chmod +x "$bin"
    [ "${WA_FAKE_BUILD_NO_BINARY:-0}" = 1 ] && rm -f "$bin"
    bin_sha=$(sha256sum "$bin" 2>/dev/null | cut -d' ' -f1)
    if [ -n "$target" ]; then target_json="\"$target\""; else target_json=null; fi
    printf '%s\n' "{\"build_schema\":1,\"kind\":\"codemode-offline-build\",\"ok\":true,\"target\":$target_json,\"binary\":\"$bin\",\"binary_sha256\":\"$bin_sha\",\"source_commit\":\"$sha\",\"source_tree\":\"$tree\",\"source_dirty\":false,\"root\":\"$(CDPATH= cd -- "$root" && pwd -P)\"}"
    exit 0 ;;
esac
exec "$WA_REAL_NODE" "$@"
]])
-- THE CARGO STAND-IN: the calls scripts/release-linux.sh makes, and for the sentinel build the
-- `compiler-artifact` message that NAMES the executable - cargo's own answer, which the script now reads
-- instead of guessing a target directory. `zig` is not installed on a test machine.
write_file(stub_bin .. "/cargo", [[#!/usr/bin/env bash
set -uo pipefail
case "${1:-}" in
  --version) echo 'cargo 1.89.0 (fixture)'; exit 0 ;;
  fetch) exit 0 ;;
  build|zigbuild)
    # ONE ARTIFACT PER PACKAGE ASKED FOR (01/12): release-linux.sh builds every bundle member but the sentinel in
    # one `-p <member> ...` call (the list is WA_BUNDLE_MEMBERS, scripts/lib/node-binaries.sh) and the sentinel
    # alone by --manifest-path. The stand-in answers exactly the packages it was asked for - no second list here.
    dir="$WA_FAKE_CARGO_DIR/release"; mkdir -p "$dir" || exit 1
    names=""; prev=""
    for a in "$@"; do [ "$prev" = -p ] && names="$names $a"; prev="$a"; done
    [ -n "$names" ] || names="wa-sentinel"
    for name in $names; do
      printf '#!/bin/sh\necho "%s 0.1.0 (fixture)"\n' "$name" > "$dir/$name" || exit 1
      chmod +x "$dir/$name"
      if [ "${WA_FAKE_CARGO_SILENT:-0}" != 1 ]; then
        printf '%s\n' "{\"reason\":\"compiler-artifact\",\"target\":{\"kind\":[\"bin\"],\"name\":\"$name\",\"crate_types\":[\"bin\"]},\"executable\":\"$dir/$name\"}"
      fi
    done
    printf '%s\n' '{"reason":"build-finished","success":true}'
    printf '    Finished release profile (fixture)\n' >&2
    exit 0 ;;
esac
printf 'stand-in cargo: unsupported %s\n' "$*" >&2; exit 1
]])
write_file(stub_bin .. "/rustc", "#!/bin/sh\nprintf 'rustc 1.89.0 (fixture %s)\\n' \"$*\"\n")
must("chmod +x '" .. stub_bin .. "/node' '" .. stub_bin .. "/cargo' '" .. stub_bin .. "/rustc'" ..
  " && ln -sf '" .. stub_bin .. "/cargo' '" .. stub_bin .. "/cargo-zigbuild'", "exec bits for the stand-ins")
for _, tool in ipairs({ "docker", "ssh", "scp" }) do
  write_file(stub_bin .. "/" .. tool, "#!/bin/sh\necho 'unexpected " .. tool .. " in release-channel-e2e' >&2\nexit 1\n")
  must("chmod +x '" .. stub_bin .. "/" .. tool .. "'")
end
local step_env = table.concat({ "export PATH=" .. stub_bin .. ":$PATH", "FAKE_GH_STATE=" .. gh_state,
  "WA_REAL_NODE=" .. real_node, "WA_FAKE_BUILD_ROOT=" .. build_root, "WA_FAKE_CARGO_DIR=" .. cargo_dir }, " ") .. "; "
local routed_exec = land.exec
land.exec = function(command, cwd, timeout) return routed_exec(step_env .. command, cwd, timeout) end

-- THE TOOLCHAIN PRECONDITION, STANDING IN FOR ITSELF (and saying so): the real
-- scripts/lib/build-requirements.sh stats a rustup toolchain, node and the pinned code-mode assets, and refuses
-- on a fixture home. It is a precondition of a real build, not a fact this row can produce, and the real file is
-- exercised by every real build. A stub that accepted a MISSING BINARY would be the opposite mistake - that is
-- what this row is for, and it is not stubbed anywhere.
local REQUIREMENTS = [[#!/usr/bin/env bash
set -uo pipefail
wa_build_env() { :; }
wa_build_provision() { :; }
wa_build_check() { printf 'present rust\npresent node\npresent assets\n'; return 0; }
]]

local function head() return must("git -C " .. repo .. " rev-parse HEAD") end
local function origin_main() return (must("git -C " .. repo .. " ls-remote origin refs/heads/main"):match("^(%x+)")) end

-- The chain a release runs, copied in from the tree under test - so this row runs THIS tree's scripts, not a
-- copy that can drift.
local function install_real_chain()
  local files = { "scripts/release-linux.sh", "scripts/publish-linux-channel.sh", "scripts/codemode-build.mjs",
    "scripts/publish-windows.sh", "scripts/stage-windows-client.py", "scripts/install-windows.ps1",
    "scripts/install.sh", "scripts/linux/bootstrap.sh", "lua/core/mcp.lua", "rust/Cargo.toml",
    "rust/wa-sentinel/Cargo.toml" }
  -- THE LIBRARY IS COPIED BY RULE, NOT BY A LIST (Fable, 24/11). This row used to copy two .mjs files by name
  -- (scripts/lib/build-receipt.mjs, scripts/lib/cargo-executable.mjs) and ce1feb5b made build-receipt.mjs import
  -- scripts/lib/main-module.mjs: the fixture then ran a receipt reader whose own import was missing and the row
  -- went red on a missing FIXTURE file instead of on the release it judges (measured 24/11: ERR_MODULE_NOT_FOUND
  -- .../land-fixture/repo/scripts/lib/main-module.mjs, imported from .../scripts/lib/build-receipt.mjs).
  -- A list of names cannot be kept true by hand, so the rule is the directory: everything beside the chain in the
  -- tree under test comes with it, and the next import a reader grows is carried without anyone remembering this
  -- line. It is also right for an OLD tree, which is the other half of this row: a tree that predates the receipt
  -- readers copies the lib it has (and no build-receipt.mjs), stages the bundle from the guessed directory, and
  -- is caught for exactly the defect this row exists for. "Copy what is there" is the rule for both trees.
  for _, relative in ipairs(files) do
    local dir = relative:match("^(.*)/[^/]+$")
    if dir then must("mkdir -p '" .. repo .. "/" .. dir .. "'", "mkdir for " .. relative) end
    must("cp -f '" .. tree_root .. "/" .. relative .. "' '" .. repo .. "/" .. relative .. "'", "copy " .. relative)
  end
  must("mkdir -p '" .. repo .. "/scripts/lib' && cp -Rf '" .. tree_root .. "/scripts/lib/.' '" .. repo .. "/scripts/lib/'",
    "copy scripts/lib by rule - the directory every import in the chain resolves against")
  -- The MCP runtime the bundle names (lua/core/mcp.lua M.RUNTIME): release-linux.sh refuses a bundle without it.
  local runtime = must("sed -n '/^M.RUNTIME={/,/}/p' '" .. repo .. "/lua/core/mcp.lua' | grep -o \"'[^']*\\.mjs'\" | tr -d \"'\"")
  for file in runtime:gmatch("%S+") do
    must("cp -f '" .. tree_root .. "/scripts/" .. file .. "' '" .. repo .. "/scripts/" .. file .. "'", "copy runtime " .. file)
  end
  must("cp -r '" .. tree_root .. "/ui' '" .. repo .. "/ui'", "copy the ui the builder stages")
  write_file(repo .. "/scripts/lib/build-requirements.sh", REQUIREMENTS)
  must("chmod +x scripts/release-linux.sh scripts/publish-linux-channel.sh scripts/lib/build-requirements.sh",
    "exec bits", repo)
  must(". '" .. tree_root .. "/scripts/lib/fake-gh.sh' && wa_fake_gh_seed_components '" .. repo .. "' '" .. gh_state .. "'",
    "seed the component release and the lock this cut pins")
  must("git add -A && git commit -q -m 'the release channel chain, as a release runs it'", "commit the chain", repo)
  must("git push -q origin main", "publish the chain", repo)
end

-- THE NODE RELEASE THE CHANNEL PACKAGES (04/12, one build per architecture): the cut's artifacts step builds the
-- static musl binaries once, and the channel step packages THOSE files (scripts/release-linux.sh --binaries), held
-- to the node release's manifest. This is that release as the real publisher writes it: node-<sha12>.manifest
-- pinning the four members for both triples the channel publishes. `says` makes the manifest name another commit.
local MEMBERS = { "wa", "wa-sentinel", "wa-term", "wa-operations-supervisor" }
local TRIPLES = { "x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl" }
local function node_release(dir, commit, says)
  local short = commit:sub(1, 12)
  must("mkdir -p '" .. dir .. "'", "the node release directory")
  local lines = { "schema=wasm-agent-node-binaries/1", "source_commit=" .. (says or commit), "codemode=embedded",
    "# target wa_sha256 wa_bytes wa-sentinel_sha256 wa-sentinel_bytes wa-term_sha256 wa-term_bytes " ..
    "wa-operations-supervisor_sha256 wa-operations-supervisor_bytes" }
  for _, triple in ipairs(TRIPLES) do
    local row = { triple }
    for _, member in ipairs(MEMBERS) do
      local file = dir .. "/" .. member .. "-" .. triple .. "-" .. short
      write_file(file, "#!/bin/sh\necho '" .. member .. " " .. triple .. " " .. short .. " (node release fixture)'\n")
      row[#row + 1] = must("sha256sum '" .. file .. "' | cut -d' ' -f1")
      row[#row + 1] = must("wc -c < '" .. file .. "' | tr -d ' '")
    end
    lines[#lines + 1] = table.concat(row, " ")
  end
  write_file(dir .. "/node-" .. short .. ".manifest", table.concat(lines, "\n") .. "\n")
end

local function channel_run(id, says)
  local dir = land.run_dir(id)
  must("mkdir -p " .. dir .. "/evidence", "the run's evidence directory")
  node_release(dir .. "/release", head(), says)
  return { id = id, tree = repo, journal = { run = id, release = true, tree = repo, tree_commit = head(),
    release_dir = dir .. "/release", artifacts = { signed = true, dir = dir .. "/release" } } }
end

-- Seed the actual Windows publisher cache *after* committing the fixture tree. The real
-- --build-only path verifies the cached ZIP and returns its receipt; the real stager then
-- checks the full commit and every member before the combined release can become Latest.
local function windows_candidate(commit)
  local version = "0.1.0-" .. commit:sub(1, 12)
  local dir = home .. "/.wasm-agent/build/windows-publish/" .. commit .. "/" .. version
  local zip = dir .. "/wasm-agent-" .. version .. "-windows-x64.zip"
  must("mkdir -p '" .. dir .. "' && python3 - '" .. zip .. "' '" .. commit .. "' <<'PY'\n" .. [[
import hashlib, json, pathlib, sys, zipfile
path, commit = pathlib.Path(sys.argv[1]), sys.argv[2]
records = []
with zipfile.ZipFile(path, 'w') as package:
    for name in ('wa.exe', 'wa-term.exe', 'wa-operations-supervisor.exe', 'wa-window.exe',
                 'WebView2Loader.dll', 'ui/index.html', 'scripts/lib/windows-bash.ps1', 'LICENSE',
                 'assets/terminal/WA-Mono-Regular.ttf', 'assets/terminal/profile.json', 'assets/terminal/LICENSE.txt', 'scripts/terminal-profile.ps1'):
        data = (name + ' from ' + commit).encode()
        package.writestr(name, data)
        records.append(dict(path=name, bytes=len(data), sha256=hashlib.sha256(data).hexdigest()))
    package.writestr('manifest.json', json.dumps(dict(schema=1, source_commit=commit,
                     target='x86_64-pc-windows-gnu', files=records)))
digest = hashlib.sha256(path.read_bytes()).hexdigest()
path.with_suffix('.zip.sha256').write_text(f'{digest}  {path.name}\n')
PY
]], "seed the same-commit Windows candidate")
end

-- ------------------------------------------------------------------ the cut: published, and FROM the receipt
behaviour.gh_authed, behaviour.gh_present = true, true
behaviour.channel_fails, behaviour.channel_wrong_commit = "", ""
setup_fixture()
install_real_chain()
local sha = head()
local short = sha:sub(1, 12)
-- The node release this cut makes, named as a tag: the freshness check compares the channel's newest entry with
-- the newest node release, and a fixture with no tag would pass that check for the wrong reason.
must("git -C " .. repo .. " tag node-" .. short, "the node release tag the cut makes")
windows_candidate(sha)
local run = channel_run("e2eA")
local passed, result = land.impl.linux(run, { signer = "local" })
eq(passed, true, "the release channel step publishes over the real scripts and the real signature (" ..
  tostring((not passed) and ((result or {}).error or "") .. ": " .. tostring((result or {}).observed or "") or "") .. ")")
contains(tostring((result or {}).detail), "published v0.1.0", "and its answer names the release it published")
contains(tostring((result or {}).detail), "fresh", "with the live verdict the freshness check gave")
eq((run.journal.linux or {}).state, "published", "the journal records the publish")
eq(#((run.journal.linux or {}).targets or {}), 2, "for both targets the channel publishes")

local out = land.run_dir("e2eA") .. "/release/linux-channel/out"
-- ONE BUILD PER ARCHITECTURE (04/12): the channel compiled nothing - no build receipt, no cargo artifacts - and the
-- bytes it bundled are the node release's own.
ok(not read_file(out .. "/wa-host.receipt.json"), "the channel step compiled no wa (no build receipt): it packages the node release")
ok(not read_file(out .. "/members.artifacts.json") and not read_file(out .. "/wa-sentinel.artifacts.json"),
  "and it compiled no other member either")
local name = "wa-linux-x64-musl-" .. short
local bundled = must("tar -xzOf '" .. out .. "/" .. name .. ".tar.gz' " .. name .. "/wa | sha256sum | cut -d' ' -f1")
local released = must("sha256sum '" .. land.run_dir("e2eA") .. "/release/wa-x86_64-unknown-linux-musl-" .. short .. "' | cut -d' ' -f1")
eq(bundled, released, "the bundle's wa IS the node release's bytes for that triple (one build per architecture)")
local manifest = read_file(out .. "/" .. name .. "/bundle.manifest") or ""
contains(manifest, "source_commit=" .. sha, "and the manifest names the commit being released")
contains(manifest, "target_triple=x86_64-unknown-linux-musl", "and the triple it was built for")
contains(manifest, "local_only=0", "and says it is not a test bundle")
-- the effect, not the command: the archive is ON the fake release, beside its signature
local tag = tostring((run.journal.linux or {}).tag or "")
contains(must("ls '" .. gh_state .. "/" .. tag .. "' 2>/dev/null"), name .. ".tar.gz",
  "the signed set was uploaded to the release " .. tag)
local assets = gh_state .. "/" .. tag
eq(must("cat '" .. gh_state .. "/latest'"), tag, "the combined release is Latest")
eq(must("cat '" .. assets .. ".commit'"), sha, "Latest targets the commit used by both packages")
eq(read_file(assets .. "/install-windows.ps1"), read_file(repo .. "/scripts/install-windows.ps1"),
  "Latest carries the tree's Windows installer")
must("sha256sum -c wa-windows-x64.zip.sha256", "the uploaded Windows ZIP matches its stable checksum", assets)
eq(must("python3 -m zipfile -l '" .. assets .. "/wa-windows-x64.zip' | grep -c '^wa.exe '"), "1",
  "the staged Windows client ZIP is on the same release")
local index_commit = tostring((run.journal.linux or {}).index_commit or "")
eq(must("git -C " .. repo .. " diff --name-only " .. sha .. " " .. index_commit),
  "lua/core/build_identity.lua\nreleases/index-linux.json",
  "the one commit the step pushed carries the index entry and the version bump, and nothing else")
contains(must("git -C " .. repo .. " show " .. index_commit .. ":releases/index-linux.json"), short,
  "and the live index on main names this release's commit")
eq(must("git -C " .. repo .. " rev-parse " .. origin_main() .. "^1"), sha, "main moved by exactly one commit, on top of the release")

-- ------------------------------------------------------------------ a receipt of ANOTHER commit is refused
-- The build's word is checked, not trusted: a receipt that describes another commit would stage bytes from a
-- source nobody released, so the step refuses by name and main does not move.
setup_fixture()
install_real_chain()
local other = must("git -C " .. repo .. " rev-parse change/one")
local before = origin_main()
local refused, why = land.impl.linux(channel_run("e2eB", other), { signer = "local" })
eq(refused, false, "a node release whose manifest names another commit stops the step")
eq((why or {}).error, "linux_channel_build_failed", "named by the publisher's own word")
contains(tostring((why or {}).observed), "build_failed", "and the observation is the publisher's refusal line")
contains(read_file(land.evidence_path("e2eB", "linux")) or "", "binaries_wrong_commit",
  "the evidence names the manifest that did not match (nothing was staged from those bytes)")
eq(origin_main(), before, "and main is untouched")

R.stop_vault()
print(string.format("release-channel-e2e ok (%d checks)", R.count()))
