# remote-bash-runs-in-the-project (step 3 of the bash-contract queue)

Branch `change/remote-bash-runs-in-the-project-0112`, base `origin/main` = 4b1b3d31a. Priority 3.
Nothing was pushed, no node was deployed, no live peer was called, and no tool description or prompt text
was edited (bash-contract step 6 owns the description). The one result-shape change is named below.

## 1. Re-measured on the base first (4b1b3d31a)

One real `wa_peer_dispatch` per row, in a scratch home, no fleet and no relay:

| # | call | base answer |
| --- | --- | --- |
| 1 | `bash {command:'pwd'}` | ran in the PEER's own directory, `cwd_source = node` |
| 2 | `bash {command:'pwd', cwd:<this session's dir>}` | ran in that path, `cwd_source = explicit` - a path that may exist only on this machine |
| 3 | `bash {command:'pwd', cwd:<this session's dir>, cwd_source:'caller_session'}` (exactly what `peer_args_with_cwd` sent) | **REFUSED**: `peer_bash_field_not_adoptable`, |
| | | "unknown field cwd_source" - the adoption path forwards only `operation start`'s declared fields |
| 4 | `bash {command:'pwd', cwd:'/no/such/place'}` | the launch failed and the operation layer substituted another directory |
| | | (`cwd_substitution`, `recorded_starting_directory_missing`) and ran there |

So on the base the caller's directory either refused the whole call (row 3 - the field the note named) or
was applied blind to the other machine (rows 2 and 4), and the answer the caller read carried no
`effective_cwd` at all (`lua/core/bash_result.lua` dropped it). The new row
`scripts/test-peer-project-cwd.lua` fails on the base at its first mapped call with row 3's refusal:

```
peer-project-cwd FAILED: the mapped call ran: {"error":"peer_bash_field_not_adoptable"}
```

## 2. The rule (one sentence, the same on both sides)

An explicit `cwd` is used as given on the peer; without one, the peer runs the call in ITS copy of the
directory the caller means - this node's mapping of that project when it has one, a directory at the same
path when that exists here - and otherwise in this node's own default directory, saying which in
`effective_cwd`/`cwd_source` and naming both fixes in `cwd_note`. This node's path is never applied to
another machine blind: the peer asks its own disk (`host.path_kind`), and a path that exists only on the
caller is not a directory there at all.

`cwd_source` values: `explicit` (the caller chose it), `project_map` (this node's mapping answered),
`project_path` (the same path exists here), `node` (this node's own directory - the honest old word for
"nothing was resolved"), plus the unchanged local `session_workspace`/`session_run`.

## 3. What changed

- **`lua/core/project_map.lua` (new)** - the one owner of the rule. `describe` (the caller's word),
  `mappings()` (reads `<data>/projects.json`, one JSON object: the caller's directory -> this node's
  directory), `exists()` (`host.path_kind`, one stat), `resolve()` (mapping, then the same path, then
  nothing) and `note()`/`fix()` (the sentence that names both fixes and the mapping file). An absent or
  unreadable mapping file answers no mappings - never a crash, never a silent default.
- **`lua/core/tools.lua`** - `peer_args_with_cwd` now sends `cwd_project` (the directory the caller MEANS)
  instead of this node's absolute path plus `cwd_source`; an explicit `cwd` still wins. `remote_batch`
  applies the same helper to every entry, so a batch's reads carry their project too (one hop, not eight).
  `launch_cwd` learned the two new sources, and `operation start` consumes `args.cwd_source` and clears it
  (the runner refuses an unknown start field by name).
- **`lua/core/server.lua`** - `wa_peer_dispatch` resolves `cwd_project` against this node's own disk before
  the adoption branch (adoption forwards to `operation start`, where a caller's project field is not a
  declared field) and attaches `cwd_note`/`cwd_project`/`fix` to whatever answer comes back, so the note
  cannot be lost on one shape and appear on another. `adopt_bash` forwards `cwd_source` instead of refusing
  it - that refusal (row 3 above) is what killed the old mechanism - so an older caller that still sends its
  own path and its own source name works again.
- **`lua/core/bash_result.lua`** - `KEEP` gains `effective_cwd`, `cwd_source` and `cwd_note` (bash contract
  point C: the result carries `effective_cwd`). Measured cost: a local command's answer is 457 bytes and the
  two keys are 106 of them; on a peer call those two keys are the only place the caller can learn which
  machine's directory answered. `cwd`/`cwd_requested`/`cwd_substitution`/`timing` stay on the record.
- **`lua/core/tool_arguments.lua`** - `cwd_project` and `cwd_source` are named as runtime fields (the
  caller's and the receiving node's word ABOUT the call), never fields of `bash` or `operation`.

Nothing was added to bash's or remote's schema or description. `cwd_project` is consumed on the peer before
dispatch and stripped from the arguments, so it never reaches a tool's field validation.

## 4. Tests

**New: `scripts/test-peer-project-cwd.lua`** - 37 checks, two scratch nodes in one process: the real
`tools.remote` caller half, the real `wa_peer_dispatch` peer half, and the transport
(`nodes.remote_call`) as the only stand-in, carrying what the real one carries (the bash budget, so the
ADOPTION path is what runs). It pins:

1. a MAPPED project runs in the peer's copy and `cwd_source = project_map`;
2. no mapping but the same path exists there: it runs there, `cwd_source = project_path`;
3. no copy at all: the peer's default, stated (`cwd_source = node`), never the caller's path, and
   `cwd_note` names the directory meant, the mapping file and the other fix;
4. a mapping that points at a directory that is gone says so;
5. a read-only project command travels in a calls batch, ONE round trip, and runs there;
6. a read-only command is a read here exactly as there, and an effect is refused in a batch whatever
   directory it means;
7. an explicit `cwd` still travels as given and wins;
8. a local command's answer says where it ran too, with the byte cost printed.

It never sends `cwd` (this node's path) and never sends `cwd_source` on the wire. Its own output:
`{"checks":37,"local_answer_bytes":457,"ok":true,"where_it_ran_bytes":106}`.

Said plainly, what it does NOT prove: the relay, the peer's signature check and two real machines - both
halves share this filesystem, so "the peer's copy" is a different DIRECTORY, not a different disk; and the
peer's `batch` branch lives in a local function (`node_capability`) that only a signed wire call reaches, so
the fixture's transport does what that branch does (the same per-entry read fence, then each entry through
the real `wa_peer_dispatch`).

**Rows updated, each because the contract they pinned changed - all named here:**

- `scripts/test-slim-settled-handle.lua` - the settled entry and the announced row now carry
  `effective_cwd`/`cwd_source` (was: dropped as a record detail). Two assertions flipped to say so.
- `scripts/test-workspace-cwd.lua` - the answer keeps `effective_cwd`/`cwd_source` but still no `cwd`,
  `cwd_requested` or `timing`, and its `attribution()` helper no longer treats those two as proof that an
  answer IS the operation record.
- `scripts/test-node-dispatch-wiring.lua` - its source-level audit found the fallthrough by the exact text
  `return toolslib.dispatch(memory, capability, args`; the fallthrough is now wrapped in `answered(...)` so
  the note reaches every shape. The audit accepts both spellings and still requires a real fallthrough.

**Pre-existing failures, measured on the base and not caused here:**

- `scripts/test-workspace-cwd.lua` through its driver `scripts/test-workspace-cwd.mjs` fails identically on
  the base at `op('await', {id = parallel-default})` with `operation_not_yours` - it is listed in
  `scripts/fast-path.exclude` (line 74) and the fast path does not run it.
- `scripts/test-remote-refusals.lua` fails in a plain scratch home with `mesh_refused/policy_unreadable`
  (`policy.json` missing) - an environment need, not a code path this change touches.

Rows run here and green (each with its own scratch home and ledger): `test-peer-project-cwd` (37),
`test-slim-bash-result` (147), `test-slim-settled-handle` (92), `test-node-dispatch-wiring` (10),
`test-remote-edit` (46), `test-remote-pending` (94), `test-remote-call-bound` (65), `test-remote-call-shape`
(89), `test-remote-image` (63), `test-remote-transfer` (466), `test-federation` (49), `test-operation-cwd`
(31), `test-operation-status-waits` (13), `test-peer-bash-changes` (17), `test-bash-field-parity` (69),
`test-bash-stdin` (11), `test-peer-bash-field-names-itself` (13), `test-tool-args-parity` (976),
`test-tool-args-walker` (4), `test-tool-dispatch-cost`, `test-prompt-golden` (20), `test-refusal-contract`
(18,468). The tree's own `wa` was built for this (see below).

## 5. Build, and which binary ran what

`cargo build --release -p wa-host --bin wa` and `-p wa-term --bin wa-term`, with
`CARGO_TARGET_DIR=/home/victor/wasm-agent/target/m-remote-bash-runs-in-the-project-0112` and
`WA_CODEMODE_ALLOW_EMPTY=1` (this checkout has no prepared code-mode assets and the build script refuses
without the flag: `code-mode assets required: set WA_CODEMODE_BUILD_ASSETS`). No Rust file in this change,
so the Lua rows are the whole surface. Two binaries ran rows, and which one is named for each because it
decided the outcome:

- **this tree's binary** (built above, NO embedded code-mode assets):
- **the installed `wa`** (`~/.local/bin/wa`, build commit 5bf3dc65, tree 6cea93e5 - older than this base)
  with `WASM_AGENT_LUA_ROOT=<this tree>`: it has the assets and loads this tree's Lua, which is the code
  this change touches.

### Rows, run one at a time with the TREE binary (each its own scratch home and ledger)

Green: `test-peer-project-cwd` 37, `test-node-dispatch-wiring` 10, `test-slim-bash-result` 147,
`test-slim-settled-handle` 92, `test-remote-edit` 46, `test-remote-pending` 94, `test-remote-call-bound` 65,
`test-remote-transfer` 466, `test-remote-field-support` 13, `test-federation` 49, `test-operation-cwd` 31,
`test-operation-status-waits` 13, `test-peer-bash-changes` 17, `test-bash-field-parity` 69,
`test-bash-stdin` 11, `test-peer-bash-field-names-itself` 13, `test-tool-args-parity` 976,
`test-tool-args-walker` 4, `test-tool-arguments` 37, `test-tool-dispatch-cost` 9, `test-refusal-contract`
18,468.

Green only with the INSTALLED binary (they need embedded code mode or its catalogue): `test-remote-call-shape`
89, `test-remote-image` 63, `test-prompt-golden` 20.

### The runner, narrowed to the rows this change touches, under the suite lock

`flock -o ~/Work/missions/.suite.lock env WA_BIN=<tree wa> WA_FAST_ROWS=/tmp/rows-rb.txt WA_FAST_JOBS=4
bash scripts/fast.sh` -> `lua 46/53 passed` (53 = my 24 rows plus the always-on core rows), `rust - no
crate touched`, `fast path FAILED (23 of 232 checks, 0 skipped, 1369s)`.

**The seven failing Lua rows are the asset-less binary, measured on the base as well.** The same seven rows,
run against a checkout of the BASE tree (`git archive 4b1b3d31a`) with the same binary, fail with the same
messages - `codemode_not_enabled` / `no embedded code-mode assets` / the tool catalogue the golden prompt
expects:

```
BASE test-remote-call-shape   : the run declared the one door (64: time), so it acts through run
BASE test-slim-settled-handle : the run block ran: codemode_not_enabled
BASE test-prompt-golden       : attempt to get length of a nil value (local 'got')
BASE test-remote-image        : this node has no embedded code-mode assets
BASE test-slim-bash-result    : the run block ran: codemode_not_enabled
BASE test-codemode-parity     : code mode is admitted for this run
BASE test-edit-aliases        : the run block answered, not a refusal
```

The other 16 failed checks are the run's always-on CONTRACT rows, none of which reads bash, remote or a cwd
field: they need a terminal (`*-pty`, `chat-start`, `undo`, `run-live`), a component bundle this worktree
does not have (`tz-component`: no `agent-core`), a sentinel (`check-deploy-on-main`) or a release channel
(`check-fresh-install`). The one adjacent to this change, `check-bash-changes-pty`, fails at "the file the
command created exists on disk" - its run block never executed, which is the same asset-less build.

### House rule, and one mistake of mine named

The queue page's G-wave rule says a landing runs no gate and a worker runs only the rows for the files it
touched. I started a FULL `bash scripts/fast.sh` first, and cancelled it (`operation cancel`, stop confirmed)
once I read that rule; the narrowed run above is what the rule asks for.

## 6. Amendments

None received during this run.

## 7. What is not done

- Not pushed, not landed: the branch is committed locally, as the mission asks.
- No live node, no relay, no second machine was used (forbidden for a mission).
- bash's and remote's descriptions are untouched (bash-contract step 6 owns them).
- The no-copy case is a note, not a hard refusal, and that is deliberate: point 2 of the brief asks for the
  peer's own default there, and refusing would refuse every remote command sent from inside a project -
  including the ones that have nothing to do with a project (`uptime` on mail). The answer carries
  `cwd_source = node`, the `effective_cwd` that really ran, and a `cwd_note`/`fix` naming both repairs.
