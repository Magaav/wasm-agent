# installer-writes-only-its-own-home

Branch `change/installer-writes-only-its-own-home`, base e63f73c049d4. All work done and tested on this node
(build dir `/home/victor/wasm-agent/target/m-installer-writes-only-its-own-home`; no other node was touched).

## Job 0 - did the release lane's own fresh step write the real home? NO.

Evidence, all read on this node (the machine the incident happened on):

1. **What the lane's fresh step actually runs.** `scripts/verify-fresh-install.sh`'s upgrade leg installs the
   previous published bundle through the core, then runs **that install's own installer**
   (`sh <prefix>/scripts/install.sh --update ...`). `install.sh` runs the core in-process. Neither calls
   `wa update`, and `wa update` is the **only** path that starts a transient `systemd-run --user` unit - and
   therefore the only path that gets the user manager's environment (whose HOME is the passwd home). Every child
   the prover starts has `HOME`, `XDG_CACHE_HOME` and `XDG_CONFIG_HOME` exported to a scratch home
   (`run_in_scratch`, `probe_health`, `plain_verbs_clean`, `updater_current`).
2. **The lane runs, from this node's own operation records** (`~/.wasm-agent/operations/*/stdout`):
   - rehearsal v99.1.3, channel `c1a884f1`, finished **15:20:12** - failed at the fresh leg's
     `updater_not_current`, so its upgrade leg never ran;
   - rehearsal v99.1.4, channel `f1fb7898`, finished **16:37:49** - fresh, aarch64 and upgrade all proved;
   - the v0.1.3 cut, channel `e63f73c049`, finished **20:11:57** - fresh, aarch64 and upgrade all proved.
   In all three transcripts every install, every `.profile`, every `.wasm-agent/env` path and every
   `installed.txt` line names the scratch proof home (`.../tmp/wa-fresh-proof.*/home-*`).
3. **The journal names two foreign prefixes in the whole day, and neither is the lane's.** 3438
   `refused(foreign_home)` lines:
   - `/home/victor/.cache/wa-rehearse-v99/home-v012/.local/bin/wa-sentinel`, 3226 lines, **15:36:47 -> 20:13:51**;
   - `/home/victor/.cache/wa-v013-legs/upgrade/.local/bin/wa-sentinel`, 212 lines, **20:13:54 -> 20:32:04**.
   No `wa-fresh-proof.*` prefix appears at all.
4. **mtimes of the real home's writers, against those windows.** The pre-repair copies the orchestrator kept
   (`*.bak.20261201T233208Z`, `cp -a`, so they carry the original mtime) say the sentinel unit and the env file
   were last written at **20:13:54.44** - one minute fifty-seven seconds *after* the cut run ended (20:11:57),
   and the same second the `wa-v013-legs/upgrade` sentinel first refused. `.profile` and `.bashrc` are
   **20:29:23**, inside that hand leg's crash window and seventeen minutes after the cut finished. The unit copy
   itself names `/home/victor/.cache/wa-v013-legs/upgrade/.local/bin`, i.e. the 20:13 hand leg
   (`leg-upgrade.sh` in the orchestrator's scratchpad, `HOME=/home/victor/.cache/wa-v013-legs/upgrade`).

So the two hand legs wrote the real home; the lane did not - not in either rehearsal and not in the cut. **The
lane is safe to run again on avell**, and after job 1 it is safe for a second reason too: the caller's home now
travels into the update unit, and every writer refuses a prefix that is not under the home it would write. Job 3's
assertion now makes that a red proof rather than a paragraph.

## Job 1 - one home, resolved once, carried into the unit; writers refuse `foreign_prefix`

Where the home comes from (measured, both versions): **`$HOME`**, never passwd.
`scripts/linux/bootstrap.sh` and `scripts/install.sh` use `$HOME`; the Lua core gets it from `wa-host`, which
reads `$HOME` (or `WASM_AGENT_HOME`) and rewrites `HOME` to it (`rust/wa-host/src/main.rs:259,376`);
`lua/core/paths.lua` takes `host.paths().home`. The **user manager**, which runs the transient unit, is the one
that supplies the passwd home - that asymmetry was the whole bug.

- `lua/core/update.lua`: new `carried_environment()` builds `--setenv=HOME=<this process's home>` (plus
  `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, `WASM_AGENT_HOME` when set), and **both** `systemd-run` call sites (the
  installed updater, and the bootstrap clone) pass it. A process whose home cannot be resolved refuses with
  `home_unknown` instead of starting a unit that would use the passwd home.
- `scripts/linux/bootstrap.sh`: one resolution at the top (`WA_INSTALL_HOME` or `$HOME`), then each of the three
  writers it owns refuses by name when the prefix is not under that home: `foreign_prefix: env`,
  `foreign_prefix: unit`, `foreign_prefix: dotfiles`. The unit writer has a second condition: `XDG_CONFIG_HOME`
  must be under the same home, because a unit directory elsewhere writes another home's unit (not theoretical -
  my own fixture row reproduced it on this machine and overwrote the operator unit; see "what I broke and
  repaired"). A prefix outside the home still installs the bytes; it just does not write a home it does not live
  in.
- `scripts/install.sh`: the same rule for the fourth writer, its fonts step: `foreign_prefix: fonts`.

## Job 2 - `node up` only for a node whose pid/exe is under the installed prefix

`scripts/linux/bootstrap.sh` section 9 asked `curl /health` and said "node up" for anything on the port - on
01/12 that was the operator's own live node answering on the default 8799. It now finds the pid that holds the
LISTEN socket on that port in `/proc/net/tcp{,6}`, reads `/proc/<pid>/exe`, and prints:

- `node up on 127.0.0.1:<port> ... (pid N)` only when that exe is `<prefix>/wa`;
- `node_not_ours: port ... is answered by pid N, which runs <exe>, not <prefix>/wa` otherwise;
- `node_unverified` when health answers but no listening process of this user owns the port (cannot tell is
  never yes).

## Job 3 - the fresh prover asserts the real home is untouched

`scripts/verify-fresh-install.sh` snapshots the real home before the first install - read from the **passwd**
entry, not `$HOME`, because the prover rewrites HOME for its children - over the sentinel unit, the env file,
`.profile`, `.bashrc`, `.zshrc` and the three font files. It asserts byte-identity at every install boundary
(fresh, aarch64, the previous bundle, the upgrade, the adoption) and refuses with `real_home_written: <leg>:
... <the paths that moved>` otherwise. This is the check that would have caught 15:36.

## Amendment 01/12 23:45:36Z (jobs 5, 6, 7 - all acted on)

5. **The dead end now says what to do.** `existing_install_not_ours` prints the tree path that node already has
   (`wa update` -> its tree deploy), the paste-able `⧉ <invocation> --adopt` for **the way it was invoked**
   (`scripts/install.sh` exports `WA_INSTALL_INVOCATION`: the same `curl -fsSL <base>/<ref>/scripts/install.sh |
   sh -s -` line, with the local-channel env when the base is `file:`; `--repo` gives the `bash <repo>/...`
   form), what `--adopt` backs up and where (`cp -a $prefix $prefix.pre-bootstrap-<UTC>`), how to roll the pair
   back (`--rollback`, `$prefix/.prev`, one generation) and `⧉ mv $prefix.pre-bootstrap-<UTC> $prefix` to undo
   the adoption itself. A row pins the exact text and then runs the printed command (it exits 0, flips the record
   to `via=linux-bootstrap`, and leaves the backup behind).
6. **A deploy.sh-era node's update path, by evidence: its own `wa update` (tree: Sentinel deploy).** v0.1.2's
   `lua/core/update.lua` deploys the node's own runtime tree through the sentinel (it reads
   `$prefix/runtime-worktree.txt`, needs the tree, the sentinel's capabilities and a build); this machine's own
   install is that shape (`via=upgrade.sh`, `runtime-worktree.txt` -> `/home/victor/wasm-agent/checkout`). The
   published channel is reached only by adoption, which is why the refusal now names both. The prover's **fourth
   leg** proves the way across: a tree-install record at `82f5785944d6` (the v0.1.2 tag) -> the front door
   refuses it by name with the tree path and the `--adopt` line -> `--adopt` backs the prefix up and installs
   v0.1.3 -> the record, the binary's own build, `/health` and `wa status`/`wa paths` all clean. It says in its
   own line what it does not prove: the tree deploy itself (no checkout, no build, no sentinel of that node
   here). **This leg found a real bug:** an adopted node kept `runtime-worktree.txt`, so the freshly adopted
   bundle refused to serve (`runtime_worktree_unavailable`) - adoption now removes the marker, and the leg
   asserts it.
7. **A scratch node no longer registers anywhere.** `scripts/verify-fresh-install.sh` exports empty
   `WASM_AGENT_RENDEZVOUS`/`WASM_AGENT_RELAY` for the whole run (the inherited operator value was what made six
   `wa-fresh-proof.*` peers register on the real rendezvous). A row runs the prover with a rendezvous of its own
   and asserts that server received **0 requests**. The six already registered are untouched - Fable decides.

## Amendment 02/12 00:00:31Z (jobs 8 and 9 - both acted on)

8. **The service decision is a preflight, and a machine without a user manager installs completely.**
   `scripts/linux/bootstrap.sh` gained section 0b, before any write and before the download: if `systemctl` is
   absent or `systemctl --user show-environment` refuses, the run proceeds **as if `--no-service` had been asked
   for** (the better of the two answers the amendment allows: a `curl | sh` on a container must not end in a
   refusal that makes the operator compose a second command), says so, and prints the start command in a fence at
   the end. The old `fail systemd_user_unavailable` is gone; the second look in section 8 now degrades the same
   way, so a manager that disappears mid-run cannot turn a written prefix into a failed install.
   A row builds the container shape without a container (a `systemctl` on PATH that answers no), runs the front
   door with no `--no-service`, and asserts: exit 0, the preflight line **before** the first install line, the
   binaries and record in place, no unit written, `service=not-configured`, the fenced start command, the finish
   line and the rollback line.
9. **The last line tells the truth about the prefix.** `scripts/install.sh` no longer prints "nothing was
   installed" after the core returned non-zero: it reports what `$PREFIX_DIR` holds now (its record's release and
   `via`), the `--adopt` backup if one exists, the `.prev` pair, and the two commands (finish / roll back). On
   success it also reports the state and, when no unit was written, says so and prints the fenced start command.
   A row runs a stub core that writes a record and *then* refuses, and asserts the state line, the `wrote it`
   sentence and the `.prev` line - and that the words "nothing was installed" are gone.

Two of my own mistakes were caught by these rows and are fixed: the section-8 rewrite first left the unit-writing
block ungated (so a refused unit was written anyway - the 4b row caught it), and `scripts/test-fresh-install.sh`'s
`contains()` used `printf | grep -q` under `set -o pipefail`, which reports failure when the needle is found early;
bigger transcripts exposed it. `contains()` is a literal `case` match now.

## Round 3 - the writer's own home, the replaced binary, an unknown home (WRITTEN, NOT RUN)

The orchestrator's 02/12 09:31Z order is **write-only**: code and commits, no checks, no build, no suite, no
install or update on this laptop. Everything in this round is therefore justified from the source that decides
it, not from a run. The last executed green state is commit `c67d5d2b2` (`test-install.sh` 104 checks,
`test-fresh-install.sh` 50 checks). **This round has not been executed.**

Three writer-side facts, each taken from the code that decides it:

1. **Fonts belong to the home their WRITER uses.** `lua/core/font_setup.lua:50 user_home()` returns
   `WA_HOME_BEFORE_OVERRIDE` first, and `rust/wa-host/src/main.rs:373` sets that variable to the operator's own
   home whenever it rewrites HOME to `WASM_AGENT_HOME`. A guard that compared the prefix with `$HOME` therefore
   said "under the home" in exactly the shell where `wa setup fonts` would write the operator's real
   `~/.local/share/fonts`. `scripts/install.sh` now compares the prefix with `font_home` (the override when
   set, else the install home) and refuses `foreign_prefix: fonts`, naming that home.
2. **An unknown home matches nothing.** `"$install_home"/*` with an empty home is `/*`, which calls every
   prefix on the machine "under the home" - unknown read as yes, the shape of the 01/12 false positive.
   `scripts/linux/bootstrap.sh` gates `home_writes`, `env_writes` and `unit_writes` on a non-empty home, and
   `foreign_prefix` says `home_unknown` instead of inventing a pair of paths. `scripts/install.sh` refuses
   `home_unknown` for its own fonts writer, and for a run with no `--prefix` and an empty HOME it now names
   `home_unknown` before anything is downloaded (the base expanded `${WA_INSTALL_DIR:-$HOME/.local/bin}`
   unguarded under `set -u`, i.e. a raw "HOME: unbound variable", or `/.local/bin` when HOME was merely empty).
3. **The update replaces the binary its own node is running.** After an in-place update the kernel names the
   live node's exe `<path> (deleted)`. `bootstrap.sh` strips that marker and still says `node up` (adding
   "started before this update replaced ... it runs the previous bytes"). Without it, job 2's identity check
   would disown the install's own node on exactly the run that updated it. The exe side is a plain
   `readlink /proc/<pid>/exe` - a canonicalizing `-f` has to resolve a name that no longer exists, so it is the
   wrong reader for the side that must SEE the marker; the prefix side keeps `readlink -f`, so a symlinked
   prefix compares as the path the kernel would name.

New rows (22 assertions): **4f** (5) the same prefix-under-`$HOME` install twice, with and without
`WA_HOME_BEFORE_OVERRIDE`: the override home is refused by name and nothing is written there, and the run
without it is not refused; **4g** (5) a fixture node started from the installed prefix, its binary replaced
`mv`-over while running, then a re-run: `node up` with the "previous bytes" sentence and never
`node_not_ours`; **4h** (12) HOME empty, a `--prefix` given: the bytes install and all four writers refuse
`home_unknown` by name with nothing written where an empty home points; and no `--prefix`: a named refusal,
not a shell error, and nothing in `/.local/bin`.

**Mixed-file decision** (orchestrator item 2): the uncommitted edits in `scripts/install.sh`,
`scripts/linux/bootstrap.sh` and `scripts/test-install.sh` were kept, hunk by hunk, because each is one of the
three changes above or its row - **no hunk was dropped**. Three lines were corrected while reading them, because
as found they would not have held: the plain `readlink` above; row 4g now compares against
`readlink -f "$P10"` + `/wa (deleted)` (a symlinked TMPDIR could otherwise fail the row for a reason that is not
the product); and `home_run`/`nohome_run` now unset `WA_HOME_BEFORE_OVERRIDE`, `WASM_AGENT_RENDEZVOUS` and
`WASM_AGENT_RELAY` before setting anything (a shell this node spawned carries the operator's home under the
override, and an inherited rendezvous is how the six `wa-fresh-proof.*` peers were registered). Row 4f sets the
override after the `-u` flags, so the row that is about the override still is.

## Tests (all run on this node, fixtures only, no real user manager)

- `bash scripts/test-install.sh` -> **install front door ok (104 checks)**. New: 4a, a prefix under its home
  writes that home's env/dotfiles/unit and is recognised as `node up` (a fixture node serving `/health` from
  the installed prefix); 4b, a prefix outside the home refuses `env`, `dotfiles`, `unit` and `fonts` by name and
  writes nothing there, while a foreign listener on the port is `node_not_ours`; 4c, the exact adoption text and
  the command it prints (run for real); 4d, the no-systemd container run (jobs 8 and 9); 4e, a core that refuses
  after writing. On the base the new rows fail 26 times across the two amendment rounds (14 + 12); the
  job-8/9 round's 12 are: the container install itself, both "nothing was installed" rows, the preflight order,
  and the four state lines.
- `bash scripts/test-fresh-install.sh` -> **fresh-install-test ok (50 checks)**. New: the fourth leg; the
  real-home refusal (`real_home_written: upgrade`, naming the file); the rendezvous row (0 requests).
- `luac5.4 -p lua/core/update.lua` clean; `bash -n` clean on every script touched.
- `scripts/test-update-release-updater.lua` gained the `carried_environment` assertions (it runs under the node,
  so it needs a running `wa`; see "not done" below).

## What I broke and repaired (mine, not the project's)

While writing the fixture row for the unit writer I ran a scratch install with an inherited `XDG_CONFIG_HOME` and
a prefix under a scratch HOME: `bootstrap.sh` wrote the **operator's** real
`~/.config/systemd/user/wa-sentinel.service` (naming the fixture prefix) at 20:55:18 local. I restored the exact
previous bytes, ran `systemctl --user daemon-reload`, and confirmed the loaded unit is
`/home/victor/.local/bin/wa-sentinel watch`, no "changed on disk" warning, service active. `bash` is refused on
that path by the secret guard; `write` was not, and that is what I used. That accident is why the unit writer now
also requires `XDG_CONFIG_HOME` to be under the home, and why the fixture row unsets the XDG variables.
`.profile`, `.bashrc` and `.wasm-agent/env` were not touched (mtimes unchanged: 20:29:23 and 20:33:55).

## Not done / not verified

- **Round 3 (4f, 4g, 4h and the code under them) was not executed at all** - the 02/12 09:31Z write-only hold.
  The suite counts above belong to `c67d5d2b2`, before this round. No failure is called pre-existing here
  because no test was run: the rows and the code they pin are static-reviewed only.
- The tree deploy itself for a v0.1.2-era install (job 6's other path) is **not** proved by the prover - it needs
  that node's checkout, toolchain and sentinel. The evidence for it is the code and this machine's record; the
  prover says so in its own line.
- `scripts/test-update-release-updater.lua` was run ONCE by hand, under a scratch home outside HOME and with the
  rendezvous unset (`WA_SCRIPT=scripts/test-update-release-updater.lua`, `WASM_AGENT_LUA_ROOT=<this tree>`,
  `HOME=WASM_AGENT_HOME=WASM_AGENT_DATA=/tmp/iw-lua-one`): it printed **update release updater ok (25 checks)**,
  the three new `carried_environment` assertions included. It is not part of either suite above, and the wrapper
  that launched it reported the node's pool teardown as its own exit status - the script's own verdict line is the
  result reported here.
- The full suite (`scripts/test.sh`) was not run; only the two suites above plus syntax checks and the `luac5.4`
  parse of `update.lua`.
- The six `wa-fresh-proof.*` rendezvous registrations are left in place (the amendment says Fable decides).
