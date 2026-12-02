# node-pid-has-one-owner — report

Branch `change/node-pid-has-one-owner` (base `origin/main` 852a101f2). All of step 0 is READ-ONLY on
the real home: nothing under `~/.local/bin` was written, deleted or restarted; the only probes were the
repository's own read-only scripts (`verify-install.sh`, `test-deploy-service-target.sh`) and
`git archive` exports into `~/.wasm-agent/tmp/`.

## Step 0 — every reader and writer of `serve.pid`

Path conventions: `<install>` = the directory holding the `wa` binary.

### Writers
| file:line | what it writes | path it uses |
|---|---|---|
| `scripts/upgrade.sh:1129` | `start_node`: `nohup <binary> serve … & echo $! > …` | `$INSTALL_DIR/serve.pid` |
| `scripts/upgrade.sh:1268` | copies `$WATCHDOG_HOME/kernel.pid` into the file (only `WA_WATCHDOG=1`) | `$INSTALL_DIR/serve.pid` |
| `scripts/upgrade.sh:1283` | `MANAGED_UNIT` branch: ends the old listener, `wait_new_listener`, writes the new pid | `$INSTALL_DIR/serve.pid` |
| `scripts/upgrade.sh:1359` | rollback: writes the pid `wait_new_listener` found after restoring | `$INSTALL_DIR/serve.pid` |
| `rust/wa-sentinel/src/main.rs:1502-1508` | after starting a child: `std::fs::write(dir.join("serve.pid"), child_pid)` | `binary.parent()/serve.pid` |
| `scripts/wa-ui.ps1:86` | Windows launcher: `Set-Content … serve.pid -Value $serverProcess.Id` | `$dir/serve.pid` |

`scripts/upgrade.sh:76`: on Linux `INSTALL_DIR="${WA_INSTALL_DIR:-$HOME/.local/bin}"` — the writer's root
defaults to the same directory avell's unit runs, but it is a *separate expression* from the readers'.

### Readers
| file:line | what it does with the pid | path it uses |
|---|---|---|
| `scripts/verify-install.sh:308` | `the listener is the recorded pid`: compares the file with `ss`'s port holder | `$INSTALL_DIR/serve.pid`, `INSTALL_DIR=$(wa_install_target)` |
| `scripts/deploy.sh:870, 884-886` | port gate: names the listener, the service and the recorded pid; refuses only when none of them names the holder | `$INSTALL_DIR/serve.pid` (`wa_install_target`) |
| `scripts/deploy.sh:2274` | the post-restart check: `LISTENER` vs `RECORDED` | `$INSTALL_DIR/serve.pid` |
| `rust/wa-sentinel/src/main.rs:1038-1089` | legacy adoption: only if the file names the live listener **and** the image proves out; else refuses by name | `<install>/serve.pid` |
| `lua/core/services_cli.lua:126-138` | `wa services` refuses a mutating verb when another process serves the node | `$WA_INSTALL_DIR/serve.pid`, `$HOME/AppData/Local/wasm-agent/serve.pid`, `$HOME/.local/share/wasm-agent/serve.pid` |
| `scripts/release-install.sh:167-175` | proves the running pid's `/proc/<pid>/exe` is the installed binary | `$INSTALL/serve.pid` |
| `scripts/sentinel-install-proof.mjs:79`, `scripts/sentinel-historical-proof.mjs:55`, `scripts/measure-sentinel-io.ps1:14` | proof/measurement tools | `<install>/serve.pid` |
| tests and review probes (`test-deploy-covering-release.sh:464`, `test-node-instances.sh:461-543`, `test-rollback-verify.sh`, `test-watchdog-upgrade.sh:118`, `test-upgrade-*.{sh,ps1}`, `test-sentinel-*.{cjs,mjs}`, `test-verify-install.mjs:58`, `test-services-cli-served.lua`, `test-guest-e2e.sh:108`, `test-first-run.ps1:69`, `test-release-install-exec.sh:106`, `review/*`) | fixtures | scratch homes only |

Not a reader of the file: `scripts/bench-fabric-transport.mjs:390` (`target.serve.pid` is an in-memory
child handle). `lua/core/build_status.lua:37` and `scripts/lib/service-target.sh:187` mention it in
comments only. `wa update` (`lua/core/update.lua`) never touches the file itself: it runs
`scripts/deploy.sh` / `scripts/upgrade.sh`.

Three path lists, one fact: `wa_install_target` (readers), `${WA_INSTALL_DIR:-$HOME/.local/bin}`
(`upgrade.sh`), and the services CLI's two historical defaults. The services CLI's list does not contain
`~/.local/bin` at all, so on this machine `wa services` reads **no** pid file and will never refuse a
mutating verb because another process serves the node.

### Which path verify-install read on avell, and why
`/home/victor/.local/bin/serve.pid` (only `serve.pid` on this machine; `~/.wasm-agent/serve.pid` and
`~/.local/share/wasm-agent/serve.pid` do not exist). It got that directory by accident of the *port
holder*, not from the unit: `wa_service_exec_start` (`scripts/lib/service-target.sh:139-152`) asks the
plain `systemctl`, which cannot see avell's **user** unit, so it answered empty and
`wa_service_install_dir` fell through to step 3 — measured claim:
`the node on port 8799 runs /home/victor/.local/bin/wa`.

Measured on avell:
- `systemctl --user show wa-serve.service -p MainPID` → `1133`;
  `FragmentPath=/home/victor/.config/systemd/user/wa-serve.service`,
  `ExecStart={ path=/home/victor/.local/bin/wa … }`.
- plain `systemctl show wa-serve.service` → empty `FragmentPath`, `MainPID=0`, empty `ExecStart`.
- `wa_install_target` → `/home/victor/.local/bin`; `wa_port_pid 8799` → `1133`; `wa_service_pid` → empty.
- `verify-install.sh` on the real install: **FAILED 2 of 79, 4 skipped** —
  `FAIL the listener is the recorded pid - serve.pid 2335382, listener 1133` and
  `FAIL shipped scripts/deploy.sh == repo - /home/victor/.local/bin/scripts/deploy.sh`.

### What wrote `2335382` there, and when
It was **the node's real pid**, written by the upgrade that restarted it — not a test, not a prove.
Evidence, in order:
- `~/.local/bin/serve.pid`: mtime `2026-12-01 11:24` local (-03:00) = `14:24Z`, content `2335382\n`.
- `~/.local/bin/installed.txt`: `via=upgrade.sh`, `at=2026-12-01T14:24:24Z`,
  `commit=81611d2af2f90d8ba02a46428e761517b4623aa3`; `deploy-state.json` `at=2026-12-01T14:24:24Z`.
  Same minute, so the upgrade run of that moment wrote the file.
- journal, user unit: `2026-12-01T11:24:23-03:00 systemd[1128]: wa-serve.service: Scheduled restart job,
  restart counter is at 1` / `Started wasm-agent node`, then `wa[2335382]` logs from
  `2026-12-01T13:35` to `21:58`, and `Stopped wasm-agent node` at `2026-12-01T22:10:18`.
  So `2335382` was the listener the unit started one second earlier.
- `scripts/upgrade.sh:998-1009` is the branch that produces exactly that: the cgroup names
  `wa-serve.service`, `Restart=always`, so `MANAGED_UNIT` is set, the old pid is ended and
  `upgrade.sh:1283` writes the pid `wait_new_listener` saw. (Not `:1129` — no second node was started;
  not `:1268` — no `wa-watchdog` is installed in `~/.local/bin`.)
- It went stale at the next boot: `2026-12-02T06:08:00-03:00 systemd[1119]: Started wasm-agent node`
  as pid `1133`. Nothing rewrites `serve.pid` on a systemd start — the only writers are `upgrade.sh`
  and the sentinel's start path, and neither runs at boot. So the record kept a pid that had been dead
  since `22:10:18` the evening before.

Fable's guess ("a test or prove wrote the real home's pid file") is **disproved**: the mtime is the
upgrade's own minute and the value was a live node of that era, which a test writing a scratch pid would
not produce.

### Is the 15-of-33 `test-deploy-service-target.sh` "an older install", or drift?
Neither: that fixture is hermetic (one temp dir, a fake install, a fake unit file, no build) and never
reads avell's install. Measured cause of the reds is the **caller's process tree**: the fixture's
`deploy.sh` inherits `turn_owner=cli` from this harness, so the deploy refuses
`deploying from a CLI turn needs a sentinel supervising the node (wa-sentinel start); none is watching`
before it reaches the check under test — every check that expects a service-target refusal then fails.
`turn_owner` (`scripts/lib/turn-guard.sh:12`) walks `/proc`, so the result depends on who started the
test, which is why base and branch fail alike. Running the same fixture from a transient user unit
(`systemd-run --user --wait --pipe`) instead of this shell's own ancestry reaches the later checks
(drop-in read, refusal restored) and then stops on a different environment fact of the fixture.
The sentence quoted in the brief, "the installed deploy.sh differs from the tree", is not from this
fixture at all — it is `verify-install.sh`'s row on avell (see below).

### The installed `deploy.sh` — real drift, and an update will not clear it
`verify-install.sh` compares the shipped copy with the *tree it runs from*. Run from a `git archive` of
each candidate commit, the row stays red while all 22 other shipped scripts match:

| tree the verifier ran from | `shipped scripts/deploy.sh == repo` |
|---|---|
| mission worktree (origin/main 852a101f2, +127) | FAIL |
| `git archive 81611d2a` (the commit `installed.txt` records) | **FAIL** |
| `git archive 42cf4aa9` = `5bf3dc65` (`deploy-result.json`) | **FAIL** |
| `git archive afa07cfd` (the commit running before it) | **FAIL** |

So it is not "avell is on an older install": `scripts/deploy.sh` is byte-identical between
`origin/main` and `81611d2a`, and the installed copy matches **none** of the four revisions tested.
Mechanism, read from the code: `upgrade.sh` ships only itself (`scripts/upgrade.sh:1298-1307`), and
`deploy.sh` ships `DEPLOY_SRC="$ROOT/scripts/deploy.sh"` (`scripts/deploy.sh:2637-2641`) — and the
sentinel resolves `<install>/scripts/deploy.sh` first (`rust/wa-sentinel/src/main.rs:2093-2163`), which
is exactly what `scripts/deploy.sh:2777-2783` says it does. A deploy run through the install therefore
copies the installed `deploy.sh` onto itself: the shipped copy is a fixed point, refreshed only when a
deploy is run from a checkout. Consequence for the update path: an update on avell executes the installed
(old) `deploy.sh`, so the update does **not** clear this drift by itself.

### What I could not read
`/home/victor/.local/bin/scripts/*` is refused by the agent's secret guard
(`secret_path_denied`: "this directory holds the code an approved connector runs"). The byte-level
verdict above therefore comes from the repository's own verifier run from `git archive` trees, not from a
content diff of the installed file. I did not work around the guard.


## Amendment acted on: `[amendment 2026-12-02T13:13:41Z from the planner]` (Fable 02/12 ~13:20Z)

The decision (1)+(2)+(3) replaces step 1-2 of the brief; nothing in it was declined. (4) the `deploy.sh`
self-copy and (5) the turn-guard leak are out of scope and untouched.

### (1) ONE function answers "which pid is the node"

`scripts/lib/service-target.sh` (the file every deploy-side reader already sources):

| function | what it does |
|---|---|
| `wa_service_scope [unit]` | the scope a unit lives in: `--user` first, then the system manager; exits 1 when no manager knows the unit. A fixture that answered with `WA_SERVICE_UNIT_FILE`/`WA_SERVICE_PID` is never asked of the host's own managers. |
| `wa_service_pid [unit]` | the unit's `MainPID`, asked in that scope (was: a bare `systemctl`, which cannot see a `--user` unit). |
| `wa_read_node_pid [unit]` | **the one answer**: fills `WA_NODE_PID`, `WA_NODE_PID_SOURCE` (`unit`/`file`/`port`/`none`), `WA_NODE_PID_CLAIM`, `WA_NODE_UNIT`. Under a unit the pid file is not read at all; without one the file counts only when it names the port holder, and a disagreement is in the sentence. |
| `wa_node_pid [unit]` | the pid alone. |

Callers, all of them now asking it instead of reading `serve.pid` themselves:

- `scripts/verify-install.sh` — `the pid on :$PORT is the node` (renamed from `the listener is the recorded pid`).
  OK means the machine's answer names the pid on the port; a stale file is red **about the record**, with both
  pids and the file's path in the sentence.
- `scripts/deploy.sh:867-901` (the port gate) and `:2274` (the post-restart check). The sentinel's
  `node.json` record is now asked only where the file is the record (`WA_NODE_PID_SOURCE != unit`).
- `scripts/release-install.sh:167` — sources `scripts/lib/service-target.sh` from its own tree/install.
- `lua/core/services_cli.lua` — `M.own_pid`, `M.unit_pid`, `M.node_pid`, and `M.supervisor` built on them;
  the unit is asked through `host.exec` (`--user` first, then the system manager) and the pid file is not read
  while the unit answers. `serve_pid_paths` also gained `~/.local/bin/serve.pid`: the list did not contain the
  directory avell's node lives in, so on that machine the CLI read no pid file at all.
- `rust/wa-sentinel/src/main.rs` — `unit_main_pid()` (new) and `adopt_legacy`: under a unit the listener is
  adopted when the unit's MainPID names it, and `serve.pid` is not read; without a unit the old rule stands.

### (2) Under a unit nobody writes `serve.pid`

- `scripts/upgrade.sh`: `record_node_pid <pid>` is the one writer; under a unit it writes nothing and removes
  the copy it finds. All four write sites go through it — the nohup start (`:1160`), the Windows
  `Start-Process` record (`:1158-1162`), the watchdog's `kernel.pid` copy (`:1303`), the managed-unit restart
  (`:1318`) and the rollback (`:1400`). `MANAGED_UNIT` is now decided by the shared answer as well as by the
  `/proc/<pid>/cgroup` read, and the upgrade removes an existing `serve.pid` as soon as it knows a unit owns
  the node (`:1032-1035`). Without a unit the file stays the record.
- `rust/wa-sentinel/src/main.rs`: the unit start path already recorded the unit's MainPID instead of spawning,
  and now also removes a `serve.pid` found beside the install.

### (3) `services_cli` uses the same function

Row 4 below. On a machine with a unit, `wa services stop|start|enable` is refused with
`served by pid <MainPID> (the unit <unit>); ask it`, instead of running beside the node.

## Rows (red on base, green on the branch)

`bash scripts/test-node-pid-has-one-owner.sh [--row unit-verify|unit-upgrade|no-unit-mismatch]` and the
last two sections of `scripts/test-services-cli-served.lua`. Registered in the gate at
`scripts/test.sh:542` (`gate_run bash scripts/test-node-pid-has-one-owner.sh`); the Lua row is a fast-path
row by name already. Hermetic: a scratch install, a scratch home, a stub `ss`/`curl` and a stub node binary,
and the machine's answer stated through the seams the library already has (`WA_SERVICE_PID`,
`WA_SERVICE_UNIT_FILE`). No real install, no real unit, no real manager.

| row | asserts | on `origin/main` (852a101f2) |
|---|---|---|
| `unit-verify` — a stale `serve.pid` beside a live unit | the pid check is **ok**, the sentence names the unit and `MainPID 4242`, and the stale pid appears nowhere in the verdict (the file is `chmod 000`) | **RED** (3 of 4): there is no such row, and the file is what is read |
| `unit-upgrade` — an upgrade under a unit | the run is not refused as a turn, it names `wa-serve.service`, the `serve.pid` copy is **removed**, and it says so | **RED** (3 of 4): the copy survives, and the removal is silent because it does not happen |
| `no-unit-mismatch` — no unit, file names 4242, port held by 1234 | **red** verdict that names both pids, the file's path, and says the file is `stale` and `not trusted` | **RED** (7 of 7): no such sentence |
| `services-cli-served` (sections 9-11) | a user unit is the supervisor (pid 4242, `source=unit`), **no pid file read**, `stop` refused, `status` gated but not mutating, the unit wins over a live pid file, a stopped unit falls back to the file | **RED** on the unit half (the CLI has no unit probe at all) |

Base evidence: a worktree at `origin/main` (`852a101f2`) with these two test files copied in — the three
shell rows above, plus the Lua row run against the same tree.

## Live check on avell (read-only)

`bash scripts/verify-install.sh` from this tree, against the real install:

- `ok the install is where the service runs it - /home/victor/.local/bin (the service wa-serve.service runs
  /home/victor/.local/bin/wa)` — now read from the **user** unit; before, the plain `systemctl` could not see
  it and the answer came from the port holder.
- `ok the pid on :8799 is the node - the unit wa-serve.service runs the node: MainPID 1133, and no serve.pid
  is read while a unit owns it; listener 1133` — the stale-file red that opened this mission is gone, and the
  file was not read.
- The remaining reds in that run are this tree, not the install: `the tree is clean` (uncommitted work) and
  `shipped scripts/{deploy,upgrade}.sh == repo` (the tree is modified on purpose).

Note: `/home/victor/.local/bin/serve.pid` is still there (2335382) — this mission never writes to, deletes from
or restarts the real install. The next upgrade run under the unit is what removes it.

The live `wa services status …` was **not** evidence for the Lua row: the installed binary embeds its own Lua
unless `WASM_AGENT_LUA_ROOT` names a tree, so the row (which runs this tree's Lua) is the evidence.

## Pre-existing failures, not touched

- `bash scripts/test-deploy-service-target.sh`: **15 of 33 on the branch and 15 of 33 on `origin/main`** — the
  fixture's `deploy.sh` inherits `turn_owner=cli` from this harness and refuses at the turn-owner gate before
  the check under test (step 0's finding). Unchanged by this patch; the count is identical on both sides.

## What I did not do

- Never touched the real install, `wa-serve.service`, or the real home's files: no write, no delete, no restart.
- Did not change (4) `deploy.sh`'s self-copy or (5) the turn-guard leak — out of scope by the amendment.
- `cargo check` of `rust/wa-sentinel` passes; I did not run its full test suite, and no row covers the Rust
  half (the sentinel's own unit path is exercised by the existing `test-node-instances.sh` suite, which needs a
  real user manager and skips here).

## Amendments acted on after the rows

- `[amendment 2026-12-02T13:37:42Z from the planner]` ("ready means the branch's own narrow selection ran
  green") and `[amendment 2026-12-02T14:06:33Z from the planner]` ("the selection run and the proof are one
  run") — the second replaces the first. Acted on as the second: the selection is not run here. It is
  `scripts/required-rows.sh origin/main` = **38 rows**, sorted list sha256
  `cb7119f5e76d642a3b6f10d91e6084163d59957b3a1e307373b442a7b6fdb288`; the prove the orchestrator queues on
  the merged tree is the run that judges it, and a second run of those rows in this worktree would not be
  ready. A `WA_FAST_ROWS` narrow run was started in this tree at load 22 and **cancelled**; the only thing it
  left behind is a built binary (`/home/victor/wasm-agent/target/m-node-pid-has-one-owner/release/wa`,
  sha256 `45cca73527836caf1e937ba54ac7f2cd61b5a6b24d8bdaafe989c0f98d931db3`), not a run.
- `[amendment 2026-12-02T14:08:13Z from the planner]` ("every worker-side row or build run PAUSES until
  stack 1b's proof has answered") — no row, `fast.sh` or `cargo` run of mine is running or waiting; nothing was
  started after that stamp.

## Pre-check (the rows this branch wrote or touched), run before the pause order

Each row run ALONE in this worktree, load measured at the start of the batch: **11.92 / 11.82** (unit rows) —
all green:

| row | result | load |
|---|---|---|
| `scripts/test-node-pid-has-one-owner.sh --row unit-verify` | ok (4 checks) | 11.92 |
| `scripts/test-node-pid-has-one-owner.sh --row unit-upgrade` | ok (4 checks) | 11.92 |
| `scripts/test-node-pid-has-one-owner.sh --row no-unit-mismatch` | ok (7 checks) | 11.82 |
| `scripts/test-services-cli-served.lua` (the two new sections) | ok (33 checks) | 11.82 |

Also, before the pause order, and unchanged by this patch: `node scripts/test-verify-install.mjs` green (22
checks), `scripts/test-services-cli.lua` green (17 checks, lifecycle half skipped: no service fixture). The
selection's other 34 rows were not run here, by the 14:06 decision.

Status: **written, pre-check pending** (the orchestrator queues the prove).

## Merge and final pre-check (amendment `2026-12-02T14:26:50Z`, orchestrator 14:27Z)

Merged `origin/main` **e7ca26afb7a1** into `change/node-pid-has-one-owner`. One conflict, in
`scripts/verify-install.sh`: upstream (7c1d631a2, lesson les-f74ed81fd1cd) asks the listener through
`wa_port_probe` (ss, then netstat, then the kernel's /proc, and "not checked" when none exists); this branch
asks the one answer for "which pid is the node". Both kept, in that order: upstream's probe is untouched, the
comparison is the one answer, and the row is now `the pid on :<port> is the node` — `test-verify-install.mjs`
filters by that name (its two `the listener is the recorded pid` lookups were updated, so its no-ss and
unnameable cases still assert what they were written for). Everything else auto-merged, including upstream's
new `wa_port_probe` beside `wa_read_node_pid` in `scripts/lib/service-target.sh`.

Pre-check on the merged tree (tip `2c5092aa5`), each row alone and in sequence, load measured at the start of
each batch: **7.05 / 6.81 / 6.81 / 7.15** — all green:

| row | result |
|---|---|
| `scripts/test-node-pid-has-one-owner.sh --row unit-verify` | ok (4 checks) |
| `… --row unit-upgrade` | ok (4 checks) |
| `… --row no-unit-mismatch` | ok (7 checks) |
| `scripts/test-services-cli-served.lua` | ok (33 checks) |
| `scripts/test-services-cli.lua` | 17 checks ok (lifecycle half skipped: no service fixture) |
| `node scripts/test-verify-install.mjs` | ok (27 checks, 0 skipped) |

The queue's prove on the merged tree is the proof; this pre-check is the cheap one the amendment allows.
