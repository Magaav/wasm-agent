# secret-guard-scripts-root: the checkout's scripts directory is not a secret root

Branch `change/secret-guard-scripts-root`, base `2104a4d8`. Implements `f5b032d9` (the guard), `efa7ced1`
(the test and its gate row), `7b756e12` (an install-directory lua root keeps its scripts a product root),
this report.

## What was wrong, re-measured

`lua/core/secret_guard.lua` added `<WASM_AGENT_LUA_ROOT>/scripts` as a secret root at base lines 64-65
(`configured()`, base line 67 calls it). The rule came from `776f563f` (18/11), whose reason was the
connector script directories: they hold the code an approved connector runs, so overwriting one script
replaced the program behind an approval.

On a node whose `WASM_AGENT_LUA_ROOT` names a checkout, that same entry refuses the repo's own tree:
`ls scripts` is 1097 files at base (1098 with this test), and every one of them was
`secret_path_denied` to `read`/`write`/`edit`/`ls`/`grep` and to a `bash` naming them.

What those files actually are, measured on this node:

- the runtime the approval covers is eight files, `lua/core/mcp.lua` `M.RUNTIME` (mcp.lua:75-76); the
  approval digest is hashed over exactly `directory..'/'..name` for those names (mcp.lua:706), and the
  child re-verifies those bytes before it spawns;
- that set is CLOSED: every relative import of the eight resolves inside it (`mcp-client.mjs:5`,
  `mcp-session.mjs:6`, `mcp-web.mjs:1-2`, `web-core.mjs:9`; the other four import nothing relative). So
  writing anything else under the checkout's scripts directory writes no approved code.
- the product script directories are a different thing: this node's install scripts directory holds 147
  entries (the runtime plus `wave-*.mjs`, `gate-*.mjs`, `lib/`), it is where `scripts/deploy.sh` points the
  sentinel's `run` scripts (`WA_SCRIPTS_DIR="$INSTALL_DIR/scripts"`, deploy.sh:138), and the agent never
  works in it. `<data>/scripts` is absent on this node and is the last candidate `mcp.lua` falls back to.

## What changed

Only the checkout entry was narrowed; nothing else was removed or widened.

- `<WASM_AGENT_LUA_ROOT>/scripts` is no longer a directory-wide root. It is held as a TREE
  (`M.TREE_SCRIPTS`), and inside it the eight `M.RUNTIME` names are refused BY NAME, with the refusal
  naming the file (`root = <tree>/scripts/mcp-client.mjs`) and the connector-code note.
- a `bash` that RUNS IN the checkout scripts directory, or names it, and also names a runtime file is
  refused: that is the protection the whole-directory rule gave (`cd scripts && mv x.mjs
  mcp-client.mjs`), kept one file narrower than before.
- a `WASM_AGENT_LUA_ROOT` that IS the install directory (`WA_INSTALL_DIR`) is NOT a tree: that names the
  product's scripts directory, which is what the sentinel runs its `run` actions from (deploy.sh:138) and
  the directory the approval covers, so it stays a root whole (`7b756e12`).
- a `WA_MCP_SCRIPT_DIR` that resolves to the checkout is held as a tree too, so an operator pointing the
  runtime at the checkout cannot turn the checkout back into a root; a `WA_MCP_SCRIPT_DIR` elsewhere stays
  a directory-wide root.
- every other root is untouched: `.wasm-agent/secrets`, `.wasm-agent/keys`, `.wasm-agent/node.key`,
  `.config/wasm-agent-sandbox`, `wasm-agent-sandbox/vault`, `memory.db*`, `<data>/scripts`,
  `~/.local/bin/scripts`, `wasm-agent-sandbox/scripts`, `<data>/mcp/requests`, `.wasm-agent/node`.
- `configured()` became `M.resolved(getenv)`, so the test can ask the guard about a tree of its own
  without a second process naming that tree (a `host.getenv` stub cannot work: the embedded loader
  resolves `dofile` paths through the same variable - measured, `lua_root_unreadable`).

## Evidence

Both runs use the installed `wa` binary reading the tree's own Lua, in a scratch `WASM_AGENT_HOME`:

- BRANCH: `WASM_AGENT_HOME=<scratch> WASM_AGENT_LUA_ROOT=<wt> WA_SCRIPT=<wt>/scripts/test-secret-guard-tree.lua
  wa --db <scratch>/db.sqlite` -> `secret guard tree ok (105 checks)`.
- BASE (`git worktree add <tmp> 2104a4d8`, the same test file copied in, same command) ->
  `a tool must be allowed it: <tmp>/scripts/test.sh -> {"error":"secret_path_denied", "root":"<tmp>/scripts"}`.
- the existing row is unchanged and still green on the branch:
  `WA_SCRIPT=<wt>/scripts/test-secret-guard.lua` -> `secret guard ok (36 checks)`. No assertion was
  deleted or loosened.

What the test asserts (scripts/test-secret-guard-tree.lua):

- section A, the env the gate row runs in: `scripts/test.sh`, `scripts/test-secret-guard.lua`,
  `scripts/lib/speed-stats.lua`, `scripts/speed/probe_common.py` are readable, `bash test.sh` from the
  checkout scripts directory is allowed, and each of the eight runtime files is refused by name with
  `note == NOTES.code`; through the tool path real use takes (`tools.dispatch` of `read` on a tree file and
  on `mcp-client.mjs`) as well as on the module.
- section B, a tree of the test's own via `resolved()`: the checkout is not a directory-wide root, its
  scripts are readable and writable, a new script may be written, the runtime is refused (read, write, and
  a shell naming it), a `WA_MCP_SCRIPT_DIR` outside the checkout is still a root, a lua root that is the
  install directory keeps that directory a root too, and no tree means no named tree.
- section C: every untouched root is still refused, including `<data>/scripts/anything.mjs` and
  `~/.local/bin/scripts/anything.mjs` (whole directories).
- section D: `secret_guard.RUNTIME` and `mcp.RUNTIME` must hold the same names, so a new runtime file
  cannot be added to one and forgotten in the other.
- the test refuses to run unless `WASM_AGENT_HOME` is a scratch directory (its `paths.data()` must live
  under it and must not hold `keys/` or `secrets/`), the same guard the existing row uses.

Wiring: `scripts/test.sh`, the row directly after `secret guard ok` (commit `efa7ced1`), grep
`secret guard tree ok`. It is not in `scripts/fast.sh`.

## How Victor tests it

In wa chat on the laptop: `read scripts/main-health.sh` returns the file, and a real secret path is still
refused by name - `~/.wasm-agent/secrets/...` with `secret_path_denied`, and `<checkout>/scripts/
web-core.mjs` refused with `root` naming that file.

## Texts to approve

None. No model- or operator-facing string changed: `M.NOTE`, `M.NOTES` (all four kinds) and the
`secret_path_denied` payload are byte-identical, and the added text is comments plus a module function
(`M.resolved`) that no tool message prints.

## Facts in the brief that were wrong

- `scripts/speed/probe-common.py` does not exist; the file is `scripts/speed/probe_common.py` (underscore).
  The test uses the real name.
- the brief's base was `8862b600`; this branch is based on `2104a4d8`. The rule and the refusal are the same.
- "tools.read of scripts/lib/speed-stats.lua answers secret_path_denied" is true only for a node whose
  `WASM_AGENT_LUA_ROOT` names a checkout. This node's own node process carries no `WASM_AGENT_LUA_ROOT`
  (its `runtime-worktree.txt` names `/home/victor/wasm-agent/checkout`, but the process env does not set
  it), so a read through the live tools succeeded here and I reproduced the refusal in a worktree with
  `WASM_AGENT_LUA_ROOT` set - the shape the gate row and a tree node have.

## Limits, stated

- The guard is still a path rule: a relative path (`scripts/mcp-client.mjs` from a cwd inside the
  checkout) is matched by neither the roots nor the tree rule, and neither did it on the base. Bash
  obfuscation is untouched, as `docs/VAULT.md` already says.
- Not run: the full `scripts/test.sh` (this branch changes Lua only, and the two guard rows were run
  directly with the same command the gate row uses), and no `cargo` build or Rust test - no Rust file is
  touched by this diff.
- `scripts/test-discriminates.sh 2104a4d8 --repo <wt>` was started under the suite lock and hit this
  node's 300 s operation deadline with no output (`deadline_exceeded`, state.json, `elapsed_ms` 300034), so
  the gate's own row-level verdict was NOT obtained here. The worktree run above (same test file, base
  `2104a4d8`, same binary) is this branch's discrimination evidence; the land gate will run its own.
- `docs/VAULT.md` was not edited: its residual-hole paragraph is about `memory.db` and the connector
  script directories, and both statements still hold.
