# main-health-fixture-and-home — main-health's reds at e36aa170 that are the runner's

Mission: find why the land fixture's `chmod +x` step fails in main-health's tree, fix the runner; get
main-health's scratch homes out of the operator store. Base `origin/main` at `1ec07fec7`, work on
`change/main-health-fixture-and-home` in this worktree. **One amendment was received and acted on in
full: 2026-12-01T17:04:08Z** (the release cut's tree placement) **and 2026-12-01T17:15:57Z** (the
installed node running the runner's tree Lua) — each has its own section below.

## 1. The eight fixture rows: not the worktree — the disk cap read a filename as work

No missing path, no read-only mount, no sparse or partial checkout: `scripts/publish-node-binaries.sh`,
`scripts/sign-release.sh` and `scripts/check-linux-channel-fresh.sh` are present and executable in
main-health's tree, and the same `chmod` works by hand. The failure is above the tree:

1. `host.exec` checks the disk cap before it spawns anything (`rust/wa-operations-runner/src/operations.rs`,
   `foreground` -> `cap_guard`), and it derived the kind of work from a **substring of the whole command
   line**. `chmod +x scripts/publish-node-binaries.sh ...` contains `publish-node-binaries`, so a chmod
   of a script was "build work".
2. main-health's run was at **85.1 %** (`WASM_AGENT_DISK_CAP` default 85), so the guard refused it:
   `{"error":"disk_cap: the root's filesystem is 85.1% full (cap 85%) ... new build work is refused by name"}`.
3. `scripts/lib/land-row.lua`'s own `shell()` read only `code`/`stdout`/`stderr`, so a refusal that
   carries no streams became **exit 1 with an empty reason** — the row's
   "fixture: exec bits failed (1)" with nothing after it, on eight rows, for a fact about the machine.
   (`lua/core/land.lua` has carried that rule since 19/11 for a step's command; the fixture's copy did not.)

The tree being a `wt-*` worktree was never the cause; the same rows are green in factory-health's tree
because those runs were under the cap.

### Fixed

* `rust/wa-operations-runner/src/operations.rs`: new `command_words()` and `operation_kind()` on top of it.
  Only the **command position** decides a kind: each segment's program, plus the script a runner is asked
  to run (`bash scripts/fast.sh`, `sudo bash deploy.sh`, `(cd rust && cargo build)`) or a subcommand's
  second word (`cargo build`, `wa update`). A name in the argument list decides nothing.
* `scripts/lib/land-row.lua`: `shell()` answers a host refusal with `code=1` and
  `stderr="host_error: <the host's own words>"`, so the next occurrence names itself.
* `docs/ONEROOT.md` (Rule 4): one paragraph saying what the kind is read from, with this measurement.

### Verified (what was run, and what it answered)

| check | result |
| --- | --- |
| `cargo test -p wa-operations-runner` (scratch HOME) | 55/55 with the change; 55/55 on the base (see "not mine" for one load flake) |
| A/B probe, **old** binary 81611d2a + this tree's Lua, `WASM_AGENT_DISK_CAP=1` | `chmod +x scripts/publish-node-binaries.sh ...` -> code 1, `host_error: disk_cap: ... new build work is refused by name` (the old red, now with its reason) |
| A/B probe, **new** binary, same cap | the same chmod -> **code 0**; and `bash scripts/publish-node-binaries.sh --check` still refused (code 1, `host_error: disk_cap: ... new build work`) — the guard is narrowed, not gone |
| `scripts/test-land-fresh.lua` with `WASM_AGENT_DISK_CAP=1` | the fixture step now passes over the cap; the row fails later at a **genuinely gated deploy step** and names `host_error: disk_cap` — both fixes in one run |
| the nine rows that were red, run by hand with the new binary | `test-land-fresh` ok (88 checks) - `test-land-gate-rows` ok (82) - `test-land-linux` ok (122) - `test-land-marks` ok (27) - `test-land-quick` ok (81) - `test-land-resume` ok (42) - `test-land-review` ok (47) - `test-land-rows` ok (137) - `test-release-channel-e2e` ok (20) |

## 2. fast-skip-count: a scratch home inside the operator store

The row defaults its scratch to `${WA_TEST_ROOT:-$(dirname "$ROOT")/.wa-test-fast-skip-$$}` — "beside the
tree". main-health's tree **is** `~/.wasm-agent/main-health/tree`, so `$(dirname "$ROOT")` is the store and
the row's own guard refused it, on every sha. Ten rows share that default (`test-backup-restore`,
`test-build-env`, `test-build-status`, `test-fast-skip-count`, `test-nodes-capabilities`,
`test-nodes-probe-parallel`, `test-rollback-verify`, `test-row-at-sha`, `test-scratch-home-lua`).

### Fixed

`scripts/fast.sh` now `mkdir -p "$work/rows"` and `export WA_TEST_ROOT="$work/rows"` — a directory inside
the run's own scratch, which the run has already proved is outside the operator store and outside the tree.
It is a directory, not the root itself, because those rows `rm -rf` what they make under it.

### Verified

From main-health's own tree (`/home/victor/.wasm-agent/main-health/tree`), read-only:

* `wa_scratch_home_guard` on the old default (`.../main-health/.wa-test-fast-skip-2589988/home`) -> exit 1,
  refused (reproduced);
* the same guard on the root the runner now names -> exit 0;
* `bash scripts/test-fast-skip-count.sh` with `WA_TEST_ROOT=<that root>` -> exit 0,
  "test-fast-skip-count: ok (...)". Nothing was written into the store.

## The amendment (2026-12-01T17:04:08Z): the release cut's tree is inside the store too

**Acted on, in full — and it needed no second change.** The planner's case is the same one: a cut's tree
lives at `~/.wasm-agent/land/release-<run>/tree`, so a row defaulting its scratch to
`$(dirname "$ROOT")/.wa-test-<name>-$$` puts a home inside the store there exactly as in main-health's tree
(the planner measured the 15:58Z cut: `…/release-20261201T155821Z-ee32cb7b/.wa-test-fast-skip-2630852/home
is the operator home or inside the operator store`). The fix is the runner's own scratch ROOT, not the
tree: `scripts/fast.sh` resolves `$work` through `wa_scratch_root`, which refuses every candidate inside
the store and settles on one outside it, and it then hands `WA_TEST_ROOT="$work/rows"` to the rows. That
holds whatever tree the runner is started from, so nothing else was needed — measured from the 15:58Z cut's
own tree:

| check (from `/home/victor/.wasm-agent/land/release-20261201T155821Z-ee32cb7b/tree`) | result |
| --- | --- |
| `wa_scratch_root wa-fast` — the root the runner resolves from that tree | `/home/victor/.wa-scratch` (outside the store) |
| the guard on the OLD default, `$(dirname "$ROOT")/.wa-test-fast-skip-2630852/home` | **exit 1**, refused (the planner's measurement reproduced) |
| the guard on `$root/rows/.wa-test-fast-skip-2630852/home` (what the runner now names) | **exit 0** |
| `bash scripts/test-fast-skip-count.sh` from that tree with `WA_TEST_ROOT="$root/rows"` | **exit 0**, "test-fast-skip-count: ok (...)" |

Two limits, said plainly: the cut's tree carries the OLD `scripts/fast.sh` until this commit lands and a
new cut is taken from main — the measurement above is what its row does with the variable the new runner
sets, not a run of the new runner inside that tree; and no row in `scripts/` places scratch beside the tree
while ignoring `WA_TEST_ROOT` (`grep` for a `dirname "$ROOT"`/default that does not consult it, plus the
`.cjs`/`.mjs` rows, returns nothing), so the one export covers the class rather than this one row.

## The second amendment (2026-12-01T17:15:57Z): the installed node ran the runner's tree Lua

**Acted on.** `fresh-install` is red under `scripts/fast.sh` because the runner exports
`WASM_AGENT_LUA_ROOT=<tree>` to every row, and the node the prover installs from a release then loads the
TREE's Lua instead of the copy inside its own bundle. Reproduced first, on this tree before the fix:
`WASM_AGENT_LUA_ROOT=$PWD bash scripts/test-fresh-install.sh` → **14 failed / 15 passed**, every failure
`fresh-install: updater_not_current: fresh: the updater beside the binary does not answer 'already runs the
newest published bundle' for v0.1.1-fixture` — the planner's measurement, on my tree.

Fixed where the installed bytes are run, so it holds for every caller (a cut's own fresh step included, not
just this row):

* `scripts/verify-fresh-install.sh`: one named helper, `drop_developer_lua_root()` (`unset
  WASM_AGENT_LUA_ROOT`), called inside every subshell that runs the INSTALLED node — `run_in_scratch`,
  `build_field`, `version_line`, `probe_health` (`serve`/`/health`) and `updater_current`
  (`wa update --check`, the one that was red).
* `scripts/test-fresh-install.sh`: a new case, "1b", makes the whole proof **again** with
  `WASM_AGENT_LUA_ROOT=$ROOT` exported and requires the fresh line, the updater line and exit 0 — so the
  row now proves the prover is immune instead of merely happening to run without the variable. **This case
  fails on the base** (it is the red reproduced above).

Verification, all on this node with the binary this tree builds:

| check | result |
| --- | --- |
| before the fix, on this tree: `WASM_AGENT_LUA_ROOT=$PWD bash scripts/test-fresh-install.sh` | **red**, "fresh-install-test FAILED (15 passed, 14 failed)", every failure `updater_not_current` |
| after the fix, bare | **green**, "fresh-install-test ok (32 checks)" |
| after the fix, with `WASM_AGENT_LUA_ROOT=$PWD` exported (the runner's shape) | **green**, "fresh-install-test ok (32 checks)" |
| the new case against the BASE prover (`git show 2e68212bd:scripts/verify-fresh-install.sh`), variable exported | **red**: "FAILED (15 passed, 17 failed)", with the three new lines failing by name — "the proof under a developer Lua root", "the fresh proof line under a developer Lua root", "the updater line under a developer Lua root" |

One trap worth writing down, because it cost a run: the first post-fix attempt was red with **7** failures for
an unrelated reason — `bootstrap: downgrade_refused(dirty_running_binary)`, because the `wa` I built earlier
in the mission came from a tree with uncommitted edits (`--build-info` said `dirty=true`). Rebuilt from the
committed tree (`f496e0cae0af`, `dirty=false`) the row is green both ways. **A fixture binary must be built
after the commit, not before it.**

`fresh-install` is a row of `scripts/fast.sh` (`check fresh-install bash scripts/test-fresh-install.sh`), so
this is the row the runner was turning red. The other rows that run an installer
(`test-install.sh`, `test-bootstrap-gate.sh`, `test-update-*`) were green in main-health's own 12:36Z run
beside the same runner, so the leak does not reach them; I did not audit them one by one.

## 3. Rows that are not mine (and were not touched)

* `scripts/test-start-directory.lua` — `disk_cap ... 85.1% full` at 12:36Z: the machine, fixed by hand at
  16:00Z. Unrelated to this change.
* Class **speed**, i.e. rows that fail inside the parallel batch on a loaded node and pass alone:
  `test-backup-restore`, `test-policy-merge-shape`, `test-release-sign`, `test-update-release-updater`,
  `test-version-repair`, `test-cli-notice`, `store-lock-watch`, `tmp-cleanliness`, `mission-amend`.
  Their rows failed at 12:36Z at load 17-23 with a landing gate and main-health's own suite on the same
  node. Not fixed here, and **not each re-verified on the base** — named as pre-existing class speed.
* One suite-level flake I checked because it could have been mine:
  `wa-operations-runner host_tests::await_returns_at_its_own_wait::a_cancelled_shell_returns_before_its_settle_finishes`
  failed twice in the whole-crate parallel run while the node was at load 17-23. It passes 12/12 alone and
  the whole crate passed 6/6 with the change and 6/6 on the base once the load dropped, so it is a timing
  assertion under load, not this change.

## What I did not verify

* **The whole fast path did not finish here.** A change to `rust/wa-operations-runner/src/operations.rs`
  makes `scripts/fast.sh` run the whole suite by design ("A Rust crate with no derived row list"), and with
  a landing gate and main-health's own suite running on the same node (load 17-23) it reached 172/460 Lua
  rows in 18 minutes with 0 failures before I cancelled it to run the rows this mission is about. The
  remaining rows of the full suite are unproven on this branch.
* main-health's node itself was not re-run (its suite is its own to run); the reproduction of both reds
  was done from its tree and its logs (`fast-e36aa170eefa.log`, `fast-logs-e36aa170eefa/`).
* The leftovers the old default created inside the store
  (`~/.wasm-agent/main-health/.wa-test-*`) were left in place: removing them is cleanup of the operator's
  store, not part of this fix. They are named here so the next reader is not surprised by them.
* The same applies to **one directory this mission made itself**:
  `~/.wasm-agent/main-health/.wa-test-probe/` (284K) was the first probe of `host.exec`'s cwd handling,
  made before either cause was known. The node's path guard refused the `rm -rf`
  ("refusing to delete ...: it is inside the node state /home/victor/.wasm-agent"), and the guard is not
  mine to break, so it stays and is named here instead.

## Files changed

```
rust/wa-operations-runner/src/operations.rs   command_words() + operation_kind() + 10 new assertions
scripts/lib/land-row.lua                     shell(): a host refusal is named, never an empty stream
scripts/fast.sh                              export WA_TEST_ROOT inside the run's own scratch
docs/ONEROOT.md                              Rule 4: what the kind is read from, with the measurement
```
