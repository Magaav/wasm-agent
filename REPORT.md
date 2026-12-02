# verify-install does not depend on `ss`

Row: **PATH without `ss` -> verdict unchanged.** Base: `origin/main` 3c3c85d36 (worktree
`/home/victor/Work/missions/verify-install-needs-no-ss/wt`, branch `change/verify-install-needs-no-ss`).

## 0. What main did (checked first, as the brief asks)

`scripts/verify-install.sh:308-315` was still the lesson's bug: `powershell.exe` first, else a bare
`ss -ltnp`, with no guard and no fallback. With `ss` absent, `LISTENER` was empty and the row failed -
`serve.pid 1234, listener none` - so a healthy install was reported as a broken one.

Already correct on main, read and left alone:

- `scripts/lib/service-target.sh` - `wa_port_pid` answers from `ss`, then `netstat -ano`, then
  `/proc/net/tcp{,6}` (the fix for the 28/10 deploy that installed over a live node).
- `scripts/deploy.sh:2264` step 7 already calls `wa_port_pid`; its `netstat` line is the MINGW branch only.
- `scripts/upgrade.sh` - `pid_on_port` and `port_busy` carry their own `/proc` fallback (28/10).
- The other `ss`/`netstat` call sites are dev/test scripts (`scripts/test-node-instances.sh`,
  `scripts/test-upgrade-ui-fonts.sh`, `scripts/test-stt-two-nodes.sh`, `scripts/test-stt-live-role.sh`) and
  Windows-only branches (`wa-ui.ps1`, `upgrade.sh`'s `WINDOWS=1` path); the `wa doctor` rows in
  `scripts/release/` and `scripts/termux/` ask nothing about ports. No verifier or doctor row besides
  `verify-install.sh` needed this, so they were not touched.

## 1. The change

- `scripts/lib/service-target.sh`: new `wa_port_probe`, the name of the probe that can answer this machine
  (`ss` | `netstat` | `proc`) or empty. It is the distinction an empty pid cannot carry: "nothing is
  listening" vs "nothing here can say". `wa_port_pid` is unchanged.
- `scripts/verify-install.sh`: the listener row asks `wa_port_pid` through `wa_port_probe` instead of `ss`
  inline; the detail names the probe that answered (`(asked via ss|netstat|proc)`); when none of the three
  exists the row is a **skip** reading `not checked: ss, netstat and /proc/net/tcp are all absent ...`, never
  a failure. An install older than the lib keeps the `powershell.exe`/`ss` probes it shipped with
  (legacy branch), and a probe that was available but found no listener is still a real FAIL.
- `scripts/test-verify-install.mjs`: the fixture's synthetic `/proc` now answers "who listens on :8799" the
  way a real one does (`net/tcp` LISTEN row, inode 4242, `1234/fd/3 -> socket:[4242]`), `verify()` takes
  env overrides, and three checks encode the row: a PATH without `ss` leaves the verdict unchanged (row ok,
  `asked via proc`), a machine with no probe at all says `not checked` and the run is not a failure, and the
  fixture PATH really carries none of `ss`/`netstat`/`lsof`/`powershell.exe` (a *directory* named `ss` does
  not mask the real utility - measured - so the test links every other tool into one directory).

## 2. Evidence

1. Green on the patched tree: `node scripts/test-verify-install.mjs` ->
   `verify install checks ok (27 checks, 0 skipped; isolated source/install fixture)`.
2. **The row is real, proved against base.** With `git show HEAD:scripts/verify-install.sh` and
   `git show HEAD:scripts/lib/service-target.sh` written back (files copied aside and restored, `git stash`
   never used), the same test exits 1 with exactly the lesson:

   ```
   AssertionError: a PATH without ss leaves the verdict unchanged:
   [{"status":"fail","name":"the listener is the recorded pid","detail":"serve.pid 1234, listener none"}]
   ```

3. Live on this node (omarchy), the same verifier run twice - once with `ss`, once with a PATH built to lack
   it (`command -v ss` answered `absent` in that PATH):

   ```
   with ss : failed=3 skipped=4  the listener is the recorded pid | serve.pid 2335382, listener 1133 (asked via ss)
   no ss   : failed=3 skipped=4  the listener is the recorded pid | serve.pid 2335382, listener 1133 (asked via proc)
   ```

   The diff of the two whole result arrays is that one `detail` string: the verdict is unchanged, only the
   probe that answered is named.
4. `bash -n` on both shell files; `node --check` on the test.

## 3. Failures that were there before this change

- `bash scripts/test-deploy-service-target.sh`: `deploy service-target FAILED (15 of 33)` on the patched
  tree **and** on base `HEAD` - the two result lists are identical (16 `ok` / 15 `FAIL`, same names).
  Pre-existing on this node, not caused here.
- Live `scripts/verify-install.sh` on this node: `verify-install FAILED (2 of 79, 4 skipped)` **after**
  this commit, and both fails are pre-existing and about this machine, not about `ss`: `shipped
  scripts/deploy.sh == repo` (the install carries a different deploy.sh) and `the listener is the recorded
  pid` - `serve.pid 2335382` names a pid that is not the one holding :8799 (1133), reported identically with
  `ss` (`asked via ss`) and without it (`asked via proc`). The run before the commit had a third fail, `the
  tree is clean`, which was this dirty worktree; it reads `ok the tree is clean` now.

## 4. Not run

- `scripts/test.sh`, `verify/b1-test.sh` (the whole gate) and the `review/*` mutation harness: not run, and
  `review/deploy-record-hardening/mutations.py` M-G (restores main's verifier and expects the test to go
  red) was not re-run either - the new checks make that mutation red for the same reason (see 2.2).
- No cargo build: no Rust file was touched, so the mission's build dir was not used.
- No push, no deploy, no proof.

## Amendments

None arrived: `brief.md` carried no `[amendment <UTC> from the planner]` stamp during this run.

## State

Ready to prove. The tip of `change/verify-install-needs-no-ss` is the commit that carries this report
(`git log -1` in the worktree); nothing was pushed.
