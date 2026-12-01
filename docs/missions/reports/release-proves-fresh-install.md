# release-proves-fresh-install

A release now ends by INSTALLING the bundle it just published, the way a machine with nothing does it, and the
summary prints one line per proof - proved, or not proved and why. Until this branch a cut published
`releases/index-linux.json` and called itself done without a single install: measured 22/11, the published
v0.1.0-alpha.16 bundle was refused by a scratch HOME (the installer fetched the verifier and not the keys it
verifies against), and the arm64 bundle had never been executed anywhere but the machine that built it.

- branch `change/release-proves-fresh-install`, base `e832e152`
- commits: `aa2ee5e1` (the prover), `ec18572e` (the `fresh` step, the plan, the report section, its row),
  `70d390c6` (the prover's fixture row, the upgrade trust root, the wiring, the docs)
- nothing was released, nothing was deployed, no key was touched, no live peer was called. Every install this
  branch made ran in a scratch HOME under `TMPDIR` (this node's `~/.wasm-agent/tmp`), with `--no-service`,
  `--join none` and `WA_NO_FONT_SETUP=1`.

## 1. What was measured before any code (and which brief facts had moved)

- **The public channel installs TODAY.** The live one-liner was run into a scratch HOME before anything was
  built: v0.1.1 (commit `2104a4d8`, newest in the channel at
  `https://raw.githubusercontent.com/Magaav/wasm-agent/main/releases/index-linux.json`) installed, the core
  was pinned by the entry's `installer_sha256` (`5859c7c8...`), the release's signature verified
  (`release-signing-9356608c52260ed9`), the binary reported its own build, `/health` answered `ok:true`
  with `build: v0.1.1`, and `<prefix>/scripts/install.sh --check` said `current`. The previous entry is
  v0.1.0 (`8862b600`), so the upgrade proof has a real release to come from.
- **The arm64 bundle runs on this x86_64 host.** `qemu-aarch64-static` is installed
  (`/usr/bin/qemu-aarch64-static`) and `/proc/sys/fs/binfmt_misc/qemu-aarch64` is an `enabled` handler, so
  an aarch64 ELF executes directly. So the aarch64 proof is attempted here, not named as missing. Checked by
  hand first: the published arm64 bundle's wa ran, and a full install with a fixture `uname` on PATH
  installed, started and answered `/health` under qemu.
- **`wa update --check` needs the install directory named.** `lua/core/update.lua:117` resolves the install
  as `WA_INSTALL_DIR`, else `$HOME/.local/bin`; with a scratch prefix and no `WA_INSTALL_DIR` the record was
  not found and the answer was "not one the release updater recognises". The unit `scripts/linux/bootstrap.sh`
  writes sets `WA_INSTALL_DIR`, and the prover exports it for every check: the record is read from the prefix
  the node actually runs from.
- **The front door's `--base` does not reach the core's index.** `scripts/install.sh` reads
  `$BASE/$REF/releases/index-linux.json`, but the core it runs reads `WA_LINUX_RELEASE_INDEX_URL` (default:
  public main). A mirror or a fixture therefore needs both. The prover sets both, so one knob moves the whole
  channel; the shape is recorded in section 7 as an observation, not fixed here.
- **`fresh` had no step and no report row.** `M.STEPS` was `... canaries, linux, report` and
  `M.report_text` printed the channel row only; the verification chain in `scripts/linux/bootstrap.sh` (SIGNED
  FIRST at line 239, then the size, the sha256 against the signed sums, bundle.manifest, files.sha256, every
  member, the ELF machine, the candidate running and naming its own build, and the ancestry verdict) is what the
  proof now holds to account.

## 2. The prover: scripts/verify-fresh-install.sh (`aa2ee5e1`)

One program, runnable by hand and by the step, that proves four things about a release and prints one line per
proof on stdout (tab separated: `proof<TAB>kind<TAB>target<TAB>proved|not_proved<TAB>detail`), a refusal named
on stderr (`fresh-install: <name>: <detail>`) and an exit code that cannot be read as a pass (0 proved, 1 a
proof failed, 2 nothing could be decided):

| proof | what it does |
| --- | --- |
| fresh | the PUBLIC one-liner (scripts/install.sh, what a new machine pastes) with `--base/--ref` at the channel, a scratch HOME and its default prefix `~/.local/bin`: the front door reads the index, fetches the core from the entry's commit and holds it to `installer_sha256`, the core verifies the release signature and every member, the installed binary must report the entry's commit, the node is started once and must answer `/health` with `ok:true` and the release's build, and `wa update --check` must say `current` |
| aarch64 | the same install for the arm64 entry under qemu-user, with a fixture `uname` on PATH answering `aarch64` (the trick `scripts/test-install.sh` uses for the platform matrix) so the core picks the arm64 bundle; missing qemu, a disabled binfmt handler or a missing arm64 entry is a NAMED `not_proved` |
| upgrade | the PREVIOUS entry installed into its own scratch HOME, then THAT install's own updater (`<prefix>/scripts/install.sh --update`, the command `wa update` runs) installs this release: record, build and `/health` must all name the new commit |
| macos / windows | always `not_proved` in one line each, with the reason (no public bundle channel), so a green summary cannot imply coverage |

The MCP Node runtime (30-60 MB, SHASUMS256-verified, downloaded by bootstrap when absent) is a stand-in answering
`v<node_version>` by default - the proof is the wa pair, the channel and the record - and **every proof line
says so**; `--with-node` downloads the real runtime instead. The scratch directory is removed on success and
KEPT on failure with its path printed.

## 3. The step: impl.fresh (`ec18572e`)

`M.STEPS` is now `... canaries, linux, fresh, report`: after the channel (there is nothing to install before
the entry exists) and before the report (the summary is where the proofs are printed). The step

- refuses by name when the run has no checkout (`fresh_without_tree`), no landed commit
  (`fresh_without_commit`) or no published channel (`fresh_no_channel` - the `linux` step's own journal
  says `published` or `already_present`);
- reads the channel at the commit that CARRIES the entry (`journal.linux.index_commit`) when the run knows it,
  never at main: the raw copy of main lags a fresh push by minutes and a proof must not be red because a CDN was
  warm;
- carries the prover's refusal up as `fresh_<name>` (`fresh_install_failed`, `fresh_health_failed`,
  `fresh_not_published`, `fresh_index_invalid`, `fresh_updater_not_current`,
  `fresh_channel_unreachable`, ...) with the whole transcript in the step's evidence file, and refuses two
  states of its own: `fresh_no_verdict` (the prover answered nothing) and `fresh_nothing_proved` (nothing on
  this machine was proved - unknown is not yes);
- records every line in `journal.fresh` and answers with a one-line detail, e.g.
  `proved 3: fresh (x86_64-unknown-linux-musl), upgrade (x86_64-unknown-linux-musl), aarch64
  (aarch64-unknown-linux-musl); not proved 2: macos, windows`.

`M.plan_steps` skips it by name on `docs-only`, `lua-scripts-only` and `components` (no bundle is
published on those paths, so "nothing installs" would be a false red), the estimate table names it (300 s
default, 0 on the three skipping paths) and the ledger row is `fresh-install`.

**The report** (`M.report_text`) gained `## install proofs`: one row per proof with target, state and detail,
the count, and the transcript path. A release journal that has no proofs yet says so:
`not proved: the install proofs did not run (<state> - <detail>)`. The end of a release therefore prints, for
example:

    | fresh | x86_64-unknown-linux-musl | proved | v0.1.1 from the public one-liner into a scratch HOME: ... |
    | aarch64 | aarch64-unknown-linux-musl | proved | v0.1.1 installed and run under qemu-user ... |
    | upgrade | x86_64-unknown-linux-musl | proved | v0.1.0 (8862b60085fb) installed from the channel, then ... |
    | macos | - | not_proved | no public bundle channel for macOS: ... |
    | windows | - | not_proved | no public bundle channel for Windows: ... |

## 4. Tests, and where they are wired

- **scripts/test-fresh-install.sh** (`70d390c6`, 29 checks, ~15 s, offline): builds a whole public channel
  out of local files - the index, the front door's core and the libs it sources, the keys that travel with the
  core, two signed bundles (`scripts/lib/release-fixture-sign.py --key A`) and a previous release - and runs
  the REAL prover against it with `--base file://DIR`. It checks the three proof lines, the
  arm64/macOS/Windows `not_proved` lines, `proved 2, not proved 3`, the signature and installer-pin lines,
  the updater's `--check`, the `/health` answer, the scratch removed on success, the two opt-out flags, and
  every refusal: `index_invalid` (a malformed entry, a foreign schema, an unparseable index),
  `channel_unreachable`, `not_published`, `install_failed` quoting `hash_mismatch` (a tampered member),
  `release_unsigned` (no signature beside the bundle) and `installer_hash_mismatch` (a core the entry does
  not pin) - each with the scratch KEPT. A non-Linux host prints a SKIP line and proves nothing.
  Wired: `scripts/fast.sh` (`check fresh-install`) and `scripts/test.sh` (the gate, Linux only).
- **scripts/test-land-fresh.lua** (`ec18572e`, 88 checks): the step through the REAL `impl.fresh` against a
  prover stand-in in `scripts/lib/land-row.lua` (same flags, same five lines, same refusal shape) - place and
  ledger name, the plan's skips, five recorded proofs and the summary that prints them, the `--ref` it reads
  the channel at, and `fresh_without_tree` / `fresh_without_commit` / `fresh_no_channel` /
  `fresh_install_failed` / `fresh_health_failed` / `fresh_not_published` / `fresh_index_invalid` /
  `fresh_nothing_proved` / `fresh_no_verdict` by name. Wired: `scripts/lib/fast-rows.sh` (the always-on
  core rows, beside `test-land-linux.lua`), so the fast path AND the gate's Lua parity run take it;
  `scripts/test-fast-rows.sh` (37 checks) judges that list against the tree and is green.
- **scripts/test-land-linux.lua**: its "the report is still last" was pinned as
  `position.linux == position.report - 1`. It is replaced by the invariant it stands for and one more: the
  report is the LAST step, and the install proof is the step right after the channel. No assertion was deleted
  or loosened - the pair says strictly more than the old line.
- **docs/LAND.md** gained the `linux` + `fresh` paragraph in the release-loop section.

Rows run on this branch (avell, 24/11), each singly with a scratch `WASM_AGENT_HOME` and this tree's Lua:
`test-land-fresh` 88, `test-land-plan` 110, `test-land-release` 74, `test-land-rows` 137,
`test-land-review` 47, `test-land-linux` 122, `test-land-quick` 81, `test-land-until` 102,
`test-land-sign` 46, `test-land-marks` 27, `test-land-gate-rows` 82, `test-land-resume` 42,
`test-land-resume-19-11` 22, `test-land-canary-step` 49, `test-land-quick-install` 23 (one half skipped
  - see section 6), `test-land-health-program` 8, `test-land-gate-log` 8, `test-land-quick-tests` 49,
`test-land-quick-components` 12, `test-land-quick-main` 26, `test-fast-rows` 37,
`test-fresh-install` 29. No pre-existing failure was found in these rows. The full suite
(`scripts/test.sh`) and the fast path as a whole were NOT run here (the wave's suite rule).

**Against the LIVE channel, three times** (this machine, 24/11): `bash scripts/verify-fresh-install.sh --commit
2104a4d88a37bb05627f166eaf47b5f32e8eacf4` answered 3 proved (fresh x86_64, aarch64 under qemu-user, upgrade
v0.1.0 -> v0.1.1), 2 not proved (macOS, Windows), in 37 s and 36 s wall (two of the three were timed; the third
answered the same five lines). That is the real path: real bundles
from `github.com/Magaav/wasm-agent/releases`, real signatures, real `/health` answers.

## 5. Texts to approve (operator-facing, verbatim)

1. `proved 3: fresh (x86_64-unknown-linux-musl), upgrade (x86_64-unknown-linux-musl), aarch64 (aarch64-unknown-linux-musl); not proved 2: macos, windows` (the step's own line: what proved, what did not)
2. `proof<TAB>fresh<TAB>x86_64-unknown-linux-musl<TAB>proved<TAB><tag> from the public one-liner into a scratch HOME: the core was pinned by the index entry and the release's signature verified, wa --build-info names <sha12>, /health answered ok:true with build <tag>, wa update --check says current; the MCP Node runtime was a stand-in answering v24.22.1 (--with-node downloads the real one)`
3. `proof<TAB>aarch64<TAB>aarch64-unknown-linux-musl<TAB>proved<TAB><tag> installed and run under qemu-user (<qemu binary>, binfmt handler enabled): the arch this machine reported came from a fixture uname on PATH, and every bundle byte that executed went through qemu, so this proves the bytes and the installer path for arm64 - not real arm64 hardware; ...`
4. `proof<TAB>upgrade<TAB>x86_64-unknown-linux-musl<TAB>proved<TAB><previous tag> (<sha12>) installed from the channel, then its own updater --update installed <tag>: the record, the binary's own build and /health all name <sha12>, and wa update --check says current; ...`
5. `proof<TAB>macos<TAB>-<TAB>not_proved<TAB>no public bundle channel for macOS: scripts/install.sh refuses by name (no_published_bundle_for_macos), so this release does not prove a Mac install` and `proof<TAB>windows<TAB>-<TAB>not_proved<TAB>no public bundle channel for Windows: Windows installs through scripts/install.ps1, which this release does not run or prove`
6. the arm64 refusals: `qemu-user for aarch64 is not installed on this machine (qemu-aarch64-static or qemu-aarch64 on PATH), so the arm64 bundle published for <sha12> cannot be executed here; install qemu-user-static, or run this proof on an arm64 node` / `qemu-user is installed (<path>) but /proc/sys/fs/binfmt_misc/qemu-aarch64 is not an enabled handler, so this kernel cannot execute an arm64 ELF; register it (systemctl restart systemd-binfmt) or run this proof on an arm64 node` / `the channel publishes no aarch64-unknown-linux-musl bundle for <sha12>, so there is no arm64 bundle to install` / `--no-aarch64 was given: the arm64 bundle of this release was NOT installed or run, here or anywhere`
7. the upgrade's own not-proved: `the channel publishes no earlier x86_64-unknown-linux-musl entry, so no machine can be running an older bundle of this channel` and `<previous tag> shipped no updater beside its binary (a machine on it updates through the old bootstrap clone), so the update path this release ships is not exercised here`
8. the step's refusals: `fresh_without_tree: this run has no checkout to prove the install from`, `fresh_without_commit: the run records no landed commit (tree_commit)`, `fresh_no_channel: no public bundle was published by this run, so there is nothing for a fresh machine to install` with `next: this step proves the channel the linux step publishes: run a release that publishes one, or skip it by name`
9. a failed proof: `fresh_<name>: this release does not install itself from its own published channel (not proved: <kinds>)` with `next: read the transcript in <evidence>, fix the channel or the bundle, then cut again: a cut whose bundle nothing can install is not done` - and `fresh_no_verdict: the install proof answered no verdict at all` / `fresh_nothing_proved: the install proof proved nothing on this machine`
10. the report section: `## install proofs` with the table `| proof | target | state | detail |`, then `<n> proved, <n> not proved (transcript: <path>)`; and for a release with no proofs yet `not proved: the install proofs did not run (<state> - <detail>)`
11. the plan's skips: `docs-only: no bundle was published, so there is nothing for a fresh machine to install`, `a Lua-only round published no bundle, so the install proof has nothing to install (it is proved by the next compiled release)`, `a components bundle is not a node bundle, so the public channel published nothing for a fresh machine to install`
12. the prover's stderr contract: `fresh-install: <name>: <detail>` with the names `channel_unreachable, index_invalid, not_published, install_failed, install_wrong_commit, record_release_mismatch, signature_not_verified, members_not_verified, installer_pin_not_checked, health_failed, health_build_mismatch, updater_not_current, previous_wrong_commit, update_failed`
13. the upgrade's trust-root line: `trust root for this install: <base>/<ref>/config/release-keys.txt (the keys the channel publishes)`
14. the row's skip line on a non-Linux host: `SKIP: the install proof runs a Linux bundle; this host is <os>`

## 6. What was NOT verified (and what would verify it)

- **No real cut was run** (the mission forbids it). The step has been exercised through `impl.fresh` against a
  stand-in and through the prover against the LIVE channel, but never as part of `wa release cut` end to end -
  the next real cut is that acceptance, and Victor's own test ("the end of `wa release cut` prints the proof
  lines; a deliberately broken index entry makes the release stop at this step by name") is the same run.
- **A real arm64 machine was not used.** The arm64 proof runs the real arm64 bytes under qemu-user with a
  fixture `uname`; CPU-level behaviour is qemu's, and the proof line says exactly that.
- **The optional remote proof on an aarch64 peer** (brief item 2, flag default off) was NOT built: the overnight
  rules forbid touching a live peer, and a scratch-HOME install on another machine is a live call. Named as not
  done, not as proved.
- `--with-node` (downloading the real MCP Node runtime during the proof) is implemented and NOT exercised
  here; every run in this branch used the stand-in, and every proof line says so.
- The full gate (`scripts/test.sh`) and the fast path as a whole were not run on this branch (the wave's suite
  rule); the rows listed in section 4 were run one at a time. `test-land-quick-install`'s second half needs
  `WA_FAST_BIN`, which only `scripts/fast.sh` sets, so it skipped that half in a singly-run row.
- The prover is Linux-only by nature; macOS and Windows are `not_proved` lines, not code paths.

## 7. Defects and observations found on the way (named, NOT fixed here)

1. **`wa --version` doubles the v on a node installed from the public channel**: the same binary prints
   `wasm-agent v0.1.1 . v2104a4d8` when its install record is not under `$HOME/.local/bin` and
   `wasm-agent v0.1.1 . vv0.1.1` when it is (measured twice, same sha256 of the binary, two scratch HOMEs).
   The second half is the install record's release tag `v0.1.1` printed with the commit label's `v` prefix.
   `wa --build-info` answers `commit=2104a4d8...` correctly in both, which is why the prover asserts the
   commit from `--build-info` and only records `--version` verbatim in the transcript.
2. **The front door's `--base/--ref` do not reach the core's index** (`scripts/install.sh` reads
   `$BASE/$REF/releases/index-linux.json`, the core reads `WA_LINUX_RELEASE_INDEX_URL`). A mirror install
   therefore mixes two sources unless the caller sets both. The prover sets both; a fix would have the front
   door export the index URL it resolved. **DOES IT MAKE A FRESH INSTALL FAIL? NO** - the default one-liner has
   no `--base` and reads one source. With `--base` alone the front door pins the mirror's core while the core
   installs the entry the PUBLIC index names (signature-verified public bytes, so not a trust break, but not the
   mirror either - it is silent when the two channels agree on the target and a named refusal
   (`installer_hash_mismatch`, `no_release_for_target`) when they do not).
3. **`wa update --check` finds no record for a non-default prefix** unless `WA_INSTALL_DIR` is set
   (`lua/core/update.lua:117-125`): it answers "its install record is not one the release updater recognises"
   for a node whose record is right there in its prefix. The unit the installer writes sets the variable, so a
   service-started node is fine; a hand-run check is not. **DOES IT MAKE A FRESH INSTALL FAIL? NO** - the install
   succeeded and the node ran in every measured case; on a fresh machine the prefix IS `$HOME/.local/bin`, where
   the check answers `current`. What it costs is an UPDATE attempt on a node installed with `--prefix`
   elsewhere: the check says unknown instead of behind, so that path refuses by name rather than installing.
4. **The secret guard refuses a scratch-hardened command by substring**: the bash tool refused
   `... /tmp/x/home/.local/bin/scripts/install.sh ...` with `lua/core/secret_guard.lua refused bash: secret
   path denied (secret_path_denied)` - the root `.local/bin/scripts` matches inside a scratch HOME path, so
   the agent cannot so much as name a scratch install's updater in a shell command. Nothing in this branch
   depends on that (the prover derives the path from a variable); the guard's roots are substring matches, and a
   scratch HOME is not the operator's.
5. **The channel's CDN lags a fresh push.** The raw copy of main served the index minutes behind on 22/11; the
   step therefore reads the index at the commit `linux` read back, which is the same file with an immutable
   URL.

## 7b. Did any fresh install FAIL? No.

Every install this branch made installed AND ran: the live x86_64 channel install (v0.1.1), the live arm64 one
under qemu-user, the live upgrade v0.1.0 -> v0.1.1, and the fixture channel's fresh and upgrade installs - each
repeated three times for the live path, every one answered @@/health@@ @@ok:true@@ and @@wa update --check@@
@@current@@. The only failures were the ones the fixture makes ON PURPOSE (a tampered member, a release with no
signature, a core the entry does not pin, a malformed/foreign/garbage index) and one bug of the prover itself
(the arm64 @@--check@@ ran without the fixture @@uname@@, so it compared the x86_64 entry with the arm64 record
and said "a newer published bundle is available"); that was this branch's harness, fixed before the runs reported
in section 4, and no proof line in those runs says anything but @@proved@@ for a proof this machine can make.

## 8. Discrimination (does each new test catch the change?)

Run by hand on a separate worktree of the base `e832e152` (`git worktree add /tmp/base-rpfi e832e152`), with
the branch's TEST files copied in and the branch's non-test changes absent:

| row | on `e832e152` |
| --- | --- |
| `scripts/test-land-fresh.lua` | `lua error: check failed: the install proof comes right after the channel it installs (got nil, want 15)` |
| `scripts/test-fresh-install.sh` | `fresh-install-test FAILED (1 passed, 28 failed)` - the prover does not exist there, so every case fails |
| `scripts/test-land-linux.lua` (changed line) | fails at `position.fresh` (nil) - the added assertion is about a step the base does not have |

`scripts/test-discriminates.sh` was not run (it has no wa binary in its scratch worktree, so it cannot judge Lua
rows, and it runs the shell rows against the base for minutes); the three judgements above are by hand and named
as such.

## 9. Factory scripts

None was edited. No factory change is proposed: the step lives inside `wa release cut`, and the orchestrator's
landing path (land-quick) runs no release steps by design.
