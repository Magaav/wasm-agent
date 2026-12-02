# nightly-real-home-guard — report

Branch `change/nightly-real-home-guard`, base `origin/main` (`7feaee826`). Written 02/12, before the 03:00 BRT
nightly. Four paths touched, three of them in the tree.

| file | change |
| --- | --- |
| `factory/nightly-suite.sh` | rules 5-8 added: the real-home guard (5), the yield (6), the 06:00 stop line (7), the per-row table (8), plus a trap so a stopped nightly stops its rows |
| `factory/test-nightly-suite.sh` | **new row**, 60 checks, fixture suite + scratch passwd, seven cases |
| `scripts/lib/lock-wait.sh` | `+ wa_lock_waiter_pids` — one owner for "who is queued on this lock" |
| `~/Work/missions/status.sh` | **outside the repo** (the operator's file): one line, the nightly's verdict. Backup beside it: `status.sh.before-nightly-guard` |

## Each item of the brief

**1. `real_home_snapshot`: eight paths, sha256 or a word that says why there is no hash.**
`real_home_paths()` in `factory/nightly-suite.sh` is the ONE list. It is the installer's own list: the three font
names are `lua/core/font_setup.lua:27` (`M.FONTS`), copied into `M.font_dir("linux", home)` = `<home>/.local/share/fonts`
(`lua/core/font_setup.lua:68-76`), and the row asserts the wrapper's three face names are still exactly those (one
check per face, plus "it is the directory the installer copies into"). The real home is the account's:
`wa_real_home()` from `factory/lib/scratch-home.sh` (the existing owner of that derivation) unless
`WA_REAL_HOME_PASSWD` names a passwd-format file — the one override, and only the row sets it. The snapshot is
`<hash>TAB<relative path>`; `nightly_hash()` answers `absent`, `not_a_file`, `unreadable` or `nohasher` where there
is no hash, because `unreadable` reported as `absent` is the quiet lie this guard exists to stop. Contents are
never read out: the row writes a secret into the fixture's `~/.wasm-agent/env` and asserts that no file in the
state dir contains it.

**2. Both snapshots in the state dir.** `nightly-<stamp>.home-before` and `nightly-<stamp>.home-after` under
`$WA_NIGHTLY_STATE` (default `~/.wasm-agent/main-health`), with their paths in the verdict (`home.before`,
`home.after`) and `home.equal` / `home.changed` as the answer.

**3. Any difference.** `result: "REAL HOME TOUCHED"` (it wins over ok/red/yielded/budget_hit_0600), `home.changed`
naming the files, one log line per changed file with the 12-char hashes before and after, then
`systemctl --user disable --now orch-nightly-suite.timer` — that unit name is `factory/units.sh:45`'s
(`orch-` + `nightly-suite`, `OnCalendar=*-*-* 03:00:00 America/Sao_Paulo`), and `WA_NIGHTLY_TIMER` moves it. The
exact command and its rc are recorded under `timer`. The row proves it with a stub `systemctl` on PATH: called
exactly once, with `--user disable --now orch-nightly-suite.timer`, and not called at all on an untouched run.
`status.sh` now prints `== nightly <result> at <stamp> (<sha8>) rows N green / M red / K did-not-run, real home
unchanged|TOUCHED: <files>` plus `, timer disabled`; its jq was checked against four synthetic verdicts (ok, touched,
refused, yielded) before it went into the operator's file.

**4. Yield.** The wrapper holds `$missions/.suite.lock` ITSELF, on fd 9, for the whole run — it used to hand the
lock to a `flock` child, and a child's lock cannot be given back. The suite runs under `setsid --wait` in its own
process group, whose pgid it writes to a file, so a stop is `SIGTERM` to the whole group and `SIGKILL` after 30 s —
every row it forked, not only the leader.
WAITER DETECTION, named: `wa_lock_waiter_pids` (`scripts/lib/lock-wait.sh`) reads `/proc/locks` and takes the rows
the kernel marks `->` as queued. lslocks cannot answer this (it lists the HOLDER only), and the inode is taken from
the last colon-separated field because the device printed there is a btrfs subvolume's and not `st_dev` (both
recorded in `lock-wait.sh` and re-measured here). A process is a waiter past the line once it has been queued for
`WA_NIGHTLY_YIELD_AFTER` (300 s, the brief's 5 minutes). The verdict records `stop.reason="yielded"`,
`stop.waiter=<pid>`, the seconds it waited and `stop.waiter_detection`.
The row blocks a REAL `flock` on the lock file, waits past the line, and asserts: result `yielded`, the waiter's pid
named, the lock free again, the timer untouched, the fixture suite gone.
THE STOP LINE: `WA_NIGHTLY_STOP_AT` (default `06:00`, local — BRT here) resolves to the next occurrence of that
time; when it arrives the wrapper stops its rows and records `budget_hit_0600` for both `result` and
`suite_result`, never red. `WA_NIGHTLY_SECONDS` (7200) stays the hard wall behind it. `@<epoch>` is a form only the
row uses. The row sets it three seconds out and asserts the run stops, is not red, exits 0 and its rows are gone.
A nightly stopped from outside (`systemctl stop`, a reboot) is the same stop plus `result:
"stopped_from_outside"`, so the morning read is not yesterday's verdict wearing today's date; the row sends a real
`SIGTERM` to the wrapper and asserts the rows stopped, the lock was freed and the verdict says so.

**5. The per-row table.** Read from the gate's own per-row record, not parsed back out of the log: the wrapper sets
`GATE_TIMINGS_TSV` into the state dir and `scripts/lib/gate-timing.sh` writes one line per `gate_run` child
(`ms<TAB>status<TAB>command`). The verdict carries `rows.items` = `[{name, status}]` for every such row, plus
`rows.ran`, `green`, `red`, `did_not_run`, and the table itself as `nightly-<stamp>.rows` (`name<TAB>green|red`).
`did_not_run` is counted against the row list of the newest COMPLETE run (`nightly-rows-plan.tsv`): the gate does not
publish its plan, so where no complete earlier run exists the count is `null` and `did_not_run_note` says why instead
of guessing. The row asserts the counts, the names, the statuses, the plain table file, the plan, and `did_not_run=1`
after a later run reached one row fewer.

## Limits I am naming rather than hiding

* **The table covers the gate's `gate_run`/`run_proof_fixture` children only.** Measured on this tree: 276 `gate_run`
  + 32 `run_proof_fixture` call sites, but also 319 `"$BIN"` invocations of which ~230 are inline rows (a `for` loop
  of `WA_SCRIPT=... "$BIN"`, a piped fixture). Those are in no per-row record, so a red inline row shows up as a
  short table plus `log_tail` (the log's last six non-empty lines, now in the verdict) rather than as a named row.
  Closing that gap is a change to `scripts/test.sh`'s own recording; the brief scoped me to the wrapper.
* **The 06:00 line means "the next 06:00".** A nightly that starts at 03:00 stops at 06:00 the same morning; a run
  started by hand in the afternoon would stop at 06:00 tomorrow (and the 7200 s budget ends it long before).
* **The timer name is a default** (`orch-nightly-suite.timer`, `factory/units.sh:45`). If it is installed under
  another name, the disable names a unit that does not exist; `WA_NIGHTLY_TIMER` is the knob, and the verdict records
  the command and its rc, so a refused disable is visible and is never reported as disabled.
* **No real nightly was run** and I did not enable the timer: the brief is write-only and the timer is Fable's.
* `status.sh`'s new line lives in the operator's file, not in the repository, and has no row of its own — the same
  as that file's STALE line (`docs/missions/reports/factory-4.md:58`).
* Two things in the wrapper are exercised only by the row's fixtures, not by a real gate: the whole `setsid`/pgid
  stop path (the real gate's rows have never been stopped by this wrapper yet) and `log_tail`.

## What was run, and what it said

* `bash factory/test-nightly-suite.sh` — **60 checks, 0 failed**, two consecutive runs at the end (plus two more
  before the last two cases were added), 15-30 s each. It covers: touched home → `REAL HOME TOUCHED` + the file
  named + the timer-disable command + both snapshots + no secret leaked; untouched run → equal snapshots, timer
  quiet, `systemctl` never called, the row table (2 ran, 1 green, 1 red, names and statuses, the plain rows file, the
  plan), the suite never inheriting the lock's descriptor; one row fewer → `did_not_run=1`; a real waiter on the lock
  → `yielded` with its pid, lock freed, rows stopped; a `SIGTERM` to the wrapper → rows stopped, lock freed, verdict
  `stopped_from_outside`; the 06:00 line → `budget_hit_0600`, not red, rows stopped; the guard list against
  `lua/core/font_setup.lua`; the account lookup against a scratch passwd (and a name the passwd does not carry →
  exit 1, never a guessed home); no suite → `refused`/`no_suite`.
* The same row against the **base** wrapper (`git show origin/main:factory/nightly-suite.sh`, run in a scratch copy —
  no stash): **60 checks, 42 failed** (wrapper sha `1398fe4043deda52`, this branch `7eb8c176…` at the time
  of the run). On main the wrapper reports `ok` over a fixture home that was rewritten, names no file, writes neither
  snapshot, calls no `systemctl`, has no `rows`, no `stop`, no `log_tail`, and runs its fixture rows to their end
  instead of yielding or stopping — every one of those is a check that fails there and passes here.
* `node scripts/test-factory-locks.mjs` — 13 checks, 0 failed (38 rows). Run because I changed the shape of the
  `flock` line in a factory script this row polices: the line now carries the `"$lock"` token its row needs.
* Nothing else: no suite, no prove, no full gate (WRITE-ONLY brief).

## Three defects the repetition found (all mine, all fixed)

1. The row's own lock probe (`flock -n <lock> true`) took the lock for milliseconds at a time, and a wrapper that
   tried to take it in one of those windows said `suite_lock_held` and ran nothing — one run of the row failed six
   checks that way. The row now waits for the wrapper's pgid file instead of probing the lock.
2. The fixture suites were named with a fixed name in a `$NAME` the wrapper never receives (`run_nightly` runs under
   `env -i`), so "the stopped suite is gone" was a **false pass** — the check matched nothing. The name is now
   substituted into the suite text and carries this run's scratch root.
3. The first TERM case signalled the row's own subshell rather than the wrapper (a function started with `&` runs in
   a subshell), so it proved nothing; and once fixed, a signal that arrived before the trap existed killed the
   wrapper and left the suite running in its own session. The wrapper now arms the trap BEFORE the suite starts and
   resolves the pgid from its file, and the row starts it with `--exec` so `$!` is the wrapper.

## Amendments acted on

* `[amendment 2026-12-02T11:19:54Z from the planner]` — load steer: read `/proc/loadavg` before running any row
  alone, run nothing while the 1-minute load is above 12, wait in ONE long foreground call. Acted on: every run after
  it began with `cat /proc/loadavg` (or a `while [ "$(cut -d. -f1 /proc/loadavg)" -gt 12 ]; do sleep 60; done`
  guard in front of it), no short-sleep loop was used, and nothing was killed that I had not started.

## Pre-existing failures

None met: the only rows run were my own row and `scripts/test-factory-locks.mjs`, and both are green.
