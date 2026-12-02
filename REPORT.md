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

## Rows (step 1-2)
Not started yet: step 0 was the ordered first deliverable.
