# secret-guard-scripts-root: the checkout's scripts directory is not a secret root

Branch `change/secret-guard-scripts-root`, base `2104a4d8`. Implements `f5b032d9` (the narrowing),
`7b756e12` (an install-directory lua root keeps its scripts a product root), `be42db4b` (the relative-name
rule and the load scanner), and this report.

## What was wrong, re-measured

`lua/core/secret_guard.lua` added `<WASM_AGENT_LUA_ROOT>/scripts` as a secret root at base lines 64-65
(`configured()`, base line 67 calls it). The rule came from `776f563f` (18/11), whose reason was the
connector script directories: they hold the code an approved connector runs, so overwriting one script
replaced the program behind an approval.

On a node whose `WASM_AGENT_LUA_ROOT` names a checkout, that same entry refuses the repo's own tree:
`ls scripts` is 1097 files at base (1098 with the test this branch adds), and every one of them was
`secret_path_denied` to `read`/`write`/`edit`/`ls`/`grep` and to a `bash` naming them.

What those files actually are, measured on this node:

- the runtime the approval covers is eight files, `lua/core/mcp.lua` `M.RUNTIME` (mcp.lua:75-76); the
  approval digest is hashed over exactly `directory..'/'..name` for those names (mcp.lua:706), and the
  child re-verifies those bytes before it spawns;
- the product script directories are a different thing: this node's install scripts directory holds 147
  entries (the runtime plus `wave-*.mjs`, `gate-*.mjs`, `lib/`), it is where `scripts/deploy.sh` points the
  sentinel's `run` scripts (`WA_SCRIPTS_DIR="$INSTALL_DIR/scripts"`, deploy.sh:138), and the agent never
  works in it. `<data>/scripts` is absent on this node and is the last candidate `mcp.lua` falls back to.

## The eight names ARE the directory, and that is now a test

Refusing eight names instead of the directory is only the same lock if no file in the set reaches anything
else under `scripts/` at run time. Section E of `scripts/test-secret-guard-tree.lua` reads all eight and
fails when one of them loads, spawns, requires, dynamically imports or resolves (`new URL(...,
import.meta.url)`) a relative path or a sibling script that is not in the set. It covers static
`from`/`import`/`export from` specifiers, `require(...)`, `import(...)`, `spawn`/`execFile`/`fork` with a
literal target, and `readFile`/`readFileSync` with a literal target.

Measured result (`secret guard tree ok (136 checks)`): every specifier in the eight resolves inside the
set (`./mcp-client-core.mjs`, `./mcp-server-core.mjs`, `./web-core.mjs`, `./web-http-outcomes.mjs`), and the
one legitimate way out is data, not a literal:

- `mcp-client-core.mjs:55` `spawn(server.program, …)` - the program the kernel sealed into the request file
  it approved (`rust/wa-capabilities`, `WA_MCP_REQUEST_SHA256`);
- `mcp-mail.mjs:73` `spawn(binding.binary, …)` - the mail-mcp binary the approved request names.

Both are on the test's allow-list by name with that reason (`SEALED_PROGRAM`), and the only child_process
binding either file imports is `spawn` (`CHILD_PROCESS_OK`), so a new binding or a new identifier target
fails the test on purpose. `readFile`/`readFileSync` targets are the request file, the seed file, the
secrets file and the web cache - all values from sealed inputs or from `<data>`, none under `scripts/`.
There is no `import(...)`, no `require(...)` and no `new URL(x, import.meta.url)` in the eight. The
allow-list mechanism is there for a future legitimate load: an entry must give its reason AND be one of the
refused names, which the test asserts, so the list cannot quietly become a hole.

The scanner is real, not a sentence: planting `import {scrape} from './sneak-scraper.mjs'` in a scratch
copy's `mcp-client.mjs` made the test fail with `mcp-client.mjs reaches ./sneak-scraper.mjs under scripts/,
which is neither one of the eight nor listed in LOADED with its reason`.

## The relative hole, closed for these eight names

Once the directory itself is open, a relative path is the obvious way in, so the rule for the runtime is
the NAME and not the spelling of the path (`lua/core/secret_guard.lua`, `named_runtime`/`resolve`):

- a file tool: the path is resolved against the call's own `cwd` when it names one (`../scripts/x` cannot
  be read as something else), and a path whose last segment is one of the eight is refused wherever it is
  written from - relative, bare (`mcp-client.mjs`), or with a cwd;
- a shell tool: a command that names one of the eight is refused, whether its cwd is the checkout's scripts
  directory, an ancestor of it, inside it, or absent (`cd scripts; cp x mcp-client.mjs`);
- the refusal carries the connector-code reason even when the root it names is a bare file name.

This is STRICTER than the base for the eight names (the base allowed `/tmp/copy/mcp-client.mjs` and a
relative path), which is the trade for opening the rest of the directory. Tested forms, all in
`scripts/test-secret-guard-tree.lua`: `tools.read({path='scripts/mcp-client.mjs'})`,
`tools.write({path='mcp-client.mjs', cwd=<tree>})`, `write scripts/web-core.mjs` with a tree cwd,
`../scripts/mcp-server-core.mjs` from the scripts directory, `mv x scripts/mcp-client.mjs`,
`cp x mcp-client.mjs` from the scripts directory and from an ancestor, `cd scripts; cp x mcp-client.mjs`,
and - still allowed - `scripts/test.sh`, `scripts/lib/speed-stats.lua`, a new file under `scripts/lib/`,
`bash scripts/test.sh` and `bash test.sh` from the scripts directory.

## What changed, in total

- `<WASM_AGENT_LUA_ROOT>/scripts` is no longer a directory-wide root: it is a TREE (`M.TREE_SCRIPTS`) and
  the eight `M.RUNTIME` names are refused by NAME inside it, with the refusal naming the file.
- a `WA_MCP_SCRIPT_DIR` that resolves to the checkout is held as a tree too, so an operator pointing the
  runtime at the checkout cannot turn the checkout back into a root.
- a `WASM_AGENT_LUA_ROOT` that IS the install directory (`WA_INSTALL_DIR`) is NOT a tree: that directory is
  what the sentinel runs its `run` actions from and what the approval covers, so it stays a root whole
  (`7b756e12`).
- every other root is untouched: `.wasm-agent/secrets`, `.wasm-agent/keys`, `.wasm-agent/node.key`,
  `.config/wasm-agent-sandbox`, `wasm-agent-sandbox/vault`, `memory.db*`, `<data>/scripts`,
  `~/.local/bin/scripts`, `wasm-agent-sandbox/scripts`, `<data>/mcp/requests`, `.wasm-agent/node`.
- `configured()` became `M.resolved(getenv)`, so the test can ask the guard about a tree of its own
  without a second process (a `host.getenv` stub cannot work: the embedded loader resolves `dofile` paths
  through the same variable - measured, `lua_root_unreadable`).

## Which nodes have that variable today (read-only measurement)

Read from each live node's own serve process, filtered to the two names; no other environment value was
printed, and nothing was changed on any peer.

| node | serve process | `WASM_AGENT_LUA_ROOT` | `WA_MCP_SCRIPT_DIR` |
| --- | --- | --- | --- |
| avell (this node) | `/home/victor/.local/bin/wa serve --port 8799` | not set | not set |
| mail | `/home/ubuntu/.local/bin/wa serve --port 8799` | not set | not set |
| nextcloud | `/home/ubuntu/.local/bin/wa serve --port 8799` | not set | not set |
| openclaw | `/home/ubuntu/.local/bin/wa serve --port 8799` | not set | not set |

openclaw is the node the brief calls `--tree`: its `/home/ubuntu/.local/bin/runtime-worktree.txt` names
`/local/projects/wasm-agent`, which `lua/core/update.lua:131-137` uses as the tree to UPDATE from - not as
the directory its Lua is loaded from. There is no `--tree` flag in `rust/wa-host/src/main.rs` and no
`set_var("WASM_AGENT_LUA_ROOT")` anywhere in the Rust: the variable is exported only by launchers
(`scripts/dev-agent.cmd:22`, `scripts/test.sh:531`, the gate and mission shells). So today the checkout
entry is inactive on all four nodes, and the refusal the brief measured comes from a process that exported
the variable - the gate, a mission test tree, or a dev shell started from the checkout.

## Evidence

Both runs use the installed `wa` binary reading the tree's own Lua, in a scratch `WASM_AGENT_HOME`:

- BRANCH: `WASM_AGENT_HOME=<scratch> WASM_AGENT_LUA_ROOT=<wt> WA_SCRIPT=<wt>/scripts/test-secret-guard-tree.lua
  wa --db <scratch>/db.sqlite` -> `secret guard tree ok (136 checks)`.
- BASE (`git worktree add <tmp> 2104a4d8`, the same test file copied in, same command) ->
  `a tool must be allowed it: <tmp>/scripts/test.sh -> {"error":"secret_path_denied", "root":"<tmp>/scripts"}`.
- the existing row is unchanged and still green on the branch:
  `WA_SCRIPT=<wt>/scripts/test-secret-guard.lua` -> `secret guard ok (36 checks)`. No assertion was
  deleted or loosened.
- the scanner's own negative control: a scratch copy with a forbidden sibling import fails, quoting the
  import and the file that made it.

The test refuses to run unless `WASM_AGENT_HOME` is a scratch directory (its `paths.data()` must live under
it and must not hold `keys/` or `secrets/`), the same guard the existing row uses.

Wiring: `scripts/test.sh`, the row directly after `secret guard ok` (commit `efa7ced1`), grep
`secret guard tree ok`. It is not in `scripts/fast.sh`.

## Preflight: run three times, red on two rows that are not this diff

`node scripts/landing-queue.mjs preflight --branch change/secret-guard-scripts-root --owner <session>` (the
gate lane, `bash scripts/fast.sh`, the tree's own freshly built binary) FAILED all three times, on the
same two rows: `scripts/test-mcp-share.lua` every time and `install-guards` twice (the first attempt had
only the first). The third attempt ran after this node installed build `42f49385` and rebuilt the tree's
binary, and the answer did not change. Neither row is this diff, and both reproduce without it:

- `install-guards` fails IDENTICALLY on the base tree at `2104a4d8` when it is launched the same way
  (measured: `test-install-guards: 72 checks, 6 failed`, every failure reading "upgrade: refused inside a
  turn running on the node it would replace"), and it fails the same way with `WASM_AGENT_IN_TURN`
  unset. So what refuses is `scripts/upgrade.sh`'s turn rule (`scripts/lib/turn-guard.sh`, `turn_owner()`
  answers node or unknown) and it does that on the base code too: not this branch. Named precisely: the
  same row PASSED in the three manual `scripts/fast.sh` runs of this tree that used the plain suite lock
  and FAILED under the gate lane, and I did not isolate why the lane's process tree reads as a turn -
  that difference is stated here as unexplained, and a preflight started from outside a node turn is what
  would settle it.
- `scripts/test-mcp-share.lua` fails only INSIDE the parallel suite (`mcp share: 2 failed of 44 checks`,
  four runs, 297-606 ms) and passes 60+ times standalone on this tree: in exactly the cleared environment
  `scripts/lib/fast-row-exec.sh` builds (every `WASM_AGENT_*`/`WA_MESH*` removed but the five it sets,
  scratch home, `TMPDIR`, 120 s watchdog), 48 times at 8-way parallelism, 12 times under 16 busy loops,
  and it PASSED in the base tree's own `scripts/fast.sh` run here (`lua 416/417 passed`, the one failure
  that run was the timing row `scripts/test-start-instant.lua`). The two failing labels are UNKNOWN: the
  runner keeps no log for a failed lua row - `fast: kept 0 failed row log(s)` - because `wa_fast_row_logs`
  matches `check-<name>.log` and `logs/<basename>.log` while `run_lua` copies to
  `logs/<basename>.log` and the scratch work dir is deleted with the run, so the row's own output never
  reaches the evidence dir. This is stated as an unresolved unknown, not as a pass.

Everything this branch adds is green in both preflight attempts and in every direct run above; the red
rows are a launcher artefact and an unexplained parallel-only row, neither of which loads
`lua/core/secret_guard.lua`.

## How Victor tests it

In wa chat on the laptop: `read scripts/main-health.sh` returns the file, and a real secret path is still
refused by name - `~/.wasm-agent/secrets/...` with `secret_path_denied`, and `<checkout>/scripts/
web-core.mjs` (or a bare `mcp-client.mjs`) refused with `root` naming that file.

## Texts to approve

None. No model- or operator-facing string changed: `M.NOTE`, `M.NOTES` (all four kinds) and the
`secret_path_denied` payload are byte-identical; the added text is comments, two module functions
(`M.resolved`, `M.TREE_SCRIPTS`/`M.RUNTIME` data) that no tool message prints, and the test's own output.

## Facts in the brief that were wrong

- `scripts/speed/probe-common.py` does not exist; the file is `scripts/speed/probe_common.py` (underscore).
- the brief's base was `8862b600`; this branch is based on `2104a4d8`. The rule and the refusal are the same.
- "tools.read of scripts/lib/speed-stats.lua answers secret_path_denied" is true only for a process that
  exports `WASM_AGENT_LUA_ROOT` naming a checkout; no node's serve process does that today (table above).

## Limits, stated

- The guard is still a path rule for the roots it keeps: a deliberately obfuscated shell command can still
  write them, as `docs/VAULT.md` already says. For the eight runtime names the rule is the name, so
  obfuscating the path no longer helps, but a copy written elsewhere and swapped in by an unguarded route is
  still outside what a path rule can see.
- The scanner reads LITERAL targets. A target computed at run time cannot be judged statically; the two
  data-driven program targets are allow-listed by name, and `readFile` with an expression argument is not
  code loading (request/seed/cache paths), so it is not scanned.
- Not run: the full `scripts/test.sh` (this branch changes Lua only, and the two guard rows were run
  directly with the same command the gate row uses), and no `cargo` build or Rust test - no Rust file is
  touched by this diff.
- `scripts/test-discriminates.sh 2104a4d8 --repo <wt>` hit this node's 300 s operation deadline with no
  output (`deadline_exceeded`, `elapsed_ms` 300034) when run by hand, so this report's discrimination
  evidence is the base-worktree run above; the land gate runs its own.
- `docs/VAULT.md` was not edited: its residual-hole paragraph is about `memory.db` and the connector script
  directories, and both statements still hold.
