# test-landing-queue under a minute of wall time

Mission: `landing-queue-test-under-a-minute` (suite, p1). Branch `change/landing-queue-test-under-a-minute`,
worktree `/home/victor/Work/missions/landing-queue-test-under-a-minute/wt`, base `origin/main` (ca7dfc9a9).

**Result**: the landing queue's 202 checks are the same 202 checks - same names, same assertions, none dropped,
weakened or merged away - in seven rows by subject, each with its own fixture. The slowest row is
`landing-queue-ship` at **19.5-20.9 s** and the seven together are **22.5-24.2 s** of wall clock in the fast
path's pool, measured three times (and 16.2-20.3 s / 18.2-23.1 s per row-start at load below 8). The one file they
came from took **535 s**. What made it 535 s was not the arrangement of the checks: it was seven refused `release`
calls, which cost 420 s of the 535.

One amendment arrived while I worked, at 2026-12-01T15:28:40Z (the merge onto origin/main): section 6 is what I did
about it. No amendment was declined.

## 1. Measured first: where the 535 s goes

Two instrumented copies of the unmodified file (in `scripts/`, deleted again after the runs), both run as
`node scripts/test-landing-queue.mjs`:

| run | instrumentation | checks | wall | load 1-min at start → end |
|---|---|---|---|---|
| A | per-`check()` delta, per free-wait loop, per `waitFor` | 202 | 535 s | 1.4 → 11.6 |
| B | every CLI spawn and every lander process, start/stop | 202 | 535 s | 5.7 → 8.9 |

Run A reproduces the brief's number (533 s measured 01/12 09:44), and both runs print `202 checks passed`,
where the brief says 192 - the file grew by ten checks since.

### Where the seconds sit

The first 140 checks cost **12 s** together; checks 141-202 cost **522 s**:

| checks | seconds |
|---|---|
| 1-20 | 3.2 |
| 21-40 | 0.8 |
| 41-60 | 1.2 |
| 61-80 | 1.6 |
| 81-100 | 0.9 |
| 101-120 | 0.3 |
| 121-140 | 3.6 |
| 141-160 | 125.3 |
| 161-180 | 194.9 |
| 181-200 | 202.3 |
| 201-202 | 0.3 |

### The checks that cost it, and what they waited on (run A, run B)

| check (the first its case reports) | seconds | what it waited on |
|---|---|---|
| `...the next waiter is granted and lands` | 60.6 | `acquire --branch change/holds --wait-seconds 60` 60.9 s (run B): its `release` had been refused, so the holder lived its whole lease |
| `checks past the holder bound are stopped and refused as checks_overrun` | 63.2 | the same leftover holder (60.9 s), then the case's own bounded land |
| `a narrow ship stopped at the bound is proven on its own plan at the door and lands` | 62.8 | the fixture stub's `sleep 60` in the static (door) tree (62.7 s, run B) |
| `...both land` (classes) | 62.0 | `acquire change/c-holds` 61.4 s, `change/c-feature` 62.5 s, `change/c-speed` 61.6 s, all behind the refused release; then a 54-poll free wait (60.4 s) |
| `a train lands every car` | 62.9 | `acquire change/t-holds` 61.4 s + three cars 61.6 / 62.4 / 61.4 s |
| `a red train EJECTS the rider its failing name reads` | 61.9 | `acquire change/r-holds` 60.4 s + three landers 60.9 / 61.0 / 61.5 s |
| `withdraw on a riding row is refused: it is the train's until it returns` | 61.1 | `acquire change/f-holds` 60.3 s + three landers 68.9 / 69.8 / 68.5 s, which include the stub's `sleep 8` and two poll loops |
| `a waiter whose queue code moved on main re-executes before it can grant` | 61.6 | the same leftover-holder pattern at the end of the file |

Everything else is **1.7 s in total**. The largest check that is not one of those blocks: `a run past its
bound under load goes on to twice the bound and lands` at 5.4 s (its checks stub sleeps 5 s on purpose) and
`a docs-only upstream move is classified as docs-only` at 1.0 s (three landings in one case).

### Every sleep, poll and timeout in the file, with what it cost

| wait | where | cost | verdict |
|---|---|---|---|
| `release --id <holder>` **without `--owner`** | 7 case blocks | **420 s** (7 x ~60) | **removed**: the queue refused each with `not_your_lease` (exit 75), the fixture ignored the exit code, and each holder then lived its whole `--wait-seconds 60` lease while the next case queued behind it. `endHolder(id)` now releases as `SESSION` (the row's owner) and throws if the queue refuses |
| the stub ship check's `sleep 60` (`STUB_SLOW_ON_LEASE=1`) | the slow-narrow ship case, run in the static door tree | 62.7 s | **6 s**: it has to be slower than the 2 s holder bound, and 6 s is 3x the bound - a minute proved nothing a second does not |
| the flaky-train stub's `sleep 8` | the flaky-name case | 8 s | **3 s**: the window has to outlast one `status` poll plus one `withdraw` spawn (~0.3 s) |
| `sleep 5; echo done` with `WA_LANDING_CHECKS_BOUND: 3` | the bound-under-load case | 5.4 s | **kept**: the check is "past the 3 s bound, allowed to twice the bound", so the command must run 3 s < t < 6 s |
| `sleep 60; echo never` with `WA_LANDING_CHECKS_BOUND: 2` | the holder-bound case | ~2.5 s | **kept**: a command far longer than the bound is the point; the 60 s materialises only if the bound breaks, which is what the check names |
| `for (i < 90 && status.verdict !== 'free') await sleep(1000)` | 13 case blocks | 62 s in run A (11 loops exited on the first ask at 0.1-0.2 s; one paid 54 polls, 60.4 s, for a queue held by a refused release) | **`waitUntilFree()`**: the same question every 250 ms, the same 90-poll bound, so it cannot wait longer than before |
| `waitFor(child, pattern, label)` polling every 100 ms | ~60 waits | ~6 s in total, at most 0.6 s each | **25 ms**: the output is already a string; the poll costs nothing |
| `for (i < 480 && !riding) sleep(250)` and `for (i < 120) sleep(500)` | the flaky-name case | 1.7 s | **100 ms / 250 ms** |
| `setTimeout(..., 1500)` after B enqueues | the refused-landing case | 1.5 s | **kept**: a settling window ("B's enqueue does not push A's merge"), not a poll for an event |
| `--wait-timeout 60` on the second lander | the lease case | 0.3 s | **kept**: it is the refusal path's own bound and it is never reached |
| `q(...)` `timeout: 120000` on every CLI spawn | all cases | 0 (nothing hung) | **kept** on purpose: it is not a wait, it is what turns a hung CLI into a named failure, and it must stay larger than the two cases whose command is `sleep 60` |

## 2. What changed

**The waiting that tested nothing** (the fix that mattered - without it a split would only have spread the same
60 s waits over seven files):

- `endHolder(id)` in the new fixture library: `release --id <n> --owner SESSION --result abandoned`. The seven
  call sites passed no `--owner`; the queue's `ownedRow()` compares the row's owner with the caller's resolved
  owner, so every one of them was refused and the exit code was dropped on the floor. A refused release now throws,
  because the fixture's silence was the bug.
- `waitUntilFree()`: the 13 one-second polls.
- the stub `sleep 60` → 6 s, the two flaky poll loops tightened, `waitFor` 100 ms → 25 ms, and the flaky
  case's fixed `sleep 8` replaced by a gate the case opens: that sleep held the train's first run open for the
  `riding` poll, and the `sleep 3` this mission first cut it to was narrow enough that the poll missed it and burned
  its whole 120 s bound in one of my own measurement runs - a flaky check, which is a weakened one. The stub now
  waits for the withdraw attempt instead of for a clock.

**The split** (so no row is minutes long, and they run in parallel): `scripts/lib/landing-queue-fixture.mjs` is the
fixture the one file had inline - origin, canonical checkout, side checkout, home with a lane token, ledger - and
the helpers the cases used (`check`, `q`, `qJson`, `lander`, `waitFor`, `git`, `branch`, `upstreamMove`, `release`,
`fixture`, `waitUntilFree`, `endHolder`, `run`). Each row calls `createQueueFixture({part})` and builds its own,
so the seven rows share nothing and the fast path's existing check pool (4 wide) runs them together:

| row (`check <name> node ...`) | file | subject | checks |
|---|---|---|---|
| `landing-queue` | `scripts/test-landing-queue.mjs` | the lease, the owner, the tree: serialization, a dead holder reclaimed, the dirty-canonical refusal, the owner proven against the ledger | 25 |
| `landing-queue-delta` | `scripts/test-landing-queue-delta.mjs` | the upstream delta and the proof: docs-only skip vs Lua retest, the preflight lane, the classifier and checked-document guards | 39 |
| `landing-queue-recovery` | `scripts/test-landing-queue-recovery.mjs` | a dead lander's unpushed merge (finished, rolled back, kept), the holder bound, the bound that must not measure load, the idle lease | 24 |
| `landing-queue-deploy` | `scripts/test-landing-queue-deploy.mjs` | the deploy pin, the deploy gate's refusals, the --locked workspace guard | 28 |
| `landing-queue-ship` | `scripts/test-landing-queue-ship.mjs` | a ship before the lease: whole-suite off the lease, a narrow plan at the door, the bound that is no dead end, the off-lease line, a static fact at the door | 16 |
| `landing-queue-train` | `scripts/test-landing-queue-train.mjs` | classes, the merge train, a red train split by reach, a flaky name ejecting instead of refusing | 17 |
| `landing-queue-lane` | `scripts/test-landing-queue-lane.mjs` | who may land: the lane and its token, the re-judged revert, a refused landing never reaching main, `withdraw`, a re-executed waiter, an unknown gate | 53 |
| | | **total** | **202** |

Two cases had to bring a fixture step with them, because the one-file suite got it from a case in another
subject: `landing-queue-train` creates `change/next-waiter` before the unknown-class case, and
`landing-queue-lane` creates `change/proven` and lands the stub `scripts/ship-check.sh` that its re-exec case
needs. Both are fixture steps, not checks.

**A detached run still owes the runner its verdict** (found by running the narrowed fast path, not by reading): as
children of a session every one of these rows detaches once (a `land` refuses a process under a `wa` CLI) with
`setsid --fork`, which returns immediately - so the row reported `ok (44ms)` ... `ok (52ms)` while its checks ran on
in a process fast.sh later killed as a leak (`fast: LEAK pid ... outlived its row and is stopped`). Seven green rows
that had proved nothing; the one-file row had the same hole, and splitting would have made it seven. The detached
run now writes its exit code to `WA_LANE_TEST_STATUS` and the process that started it waits for that file and exits
with it: the row takes as long as its checks and reports their verdict. Measured in the row's own shape (a session
ancestor): 25 checks 2.8 s exit 0, 53 checks 9.5 s exit 0, and a deliberately failing check exits 1 with its `FAIL`
line on the row's own stdout. `scripts/test-landing-baseline.mjs` has the same detach and the same hole - named in
section 5, not changed here (it is not one of this mission's files).

**Wiring**: `scripts/fast.sh` runs the seven rows where it ran one (same `check` pool; the same ship-select AREA
rule selects them, since they are all `landing-*`); `scripts/test.sh` (the nightly gate) runs all seven too, or
the gate would have lost 177 of the 202 checks; `docs/LANDING-QUEUE.md` now says seven rows and the real count
(it claimed "43 checks, ~13 s"); `scripts/reach-exceptions.tsv` names the file the re-exec case lives in now.
No change to `scripts/landing-queue.mjs` or `scripts/lib/landing-queue.mjs`.

## 3. The count, check by check

**202 before, 202 after.** Proved mechanically, not by eye: a script extracts every `check(...)` name from the old
file (`git show HEAD~1:scripts/test-landing-queue.mjs`) and from the seven new ones and compares the multisets -
`check() call sites: before 200 after 200, dropped 0, added 0, identical multisets: true` (200 call sites, 202
executions: one site loops over the three worker markers `WASM_AGENT_SESSION_ID`, `WA_SESSION_ID`, `WA_MISSION`).
Each row runs green on its own and prints its own count:

| row | last line of its own run |
|---|---|
| `landing-queue` | `landing queue (lease): 25 checks passed` |
| `landing-queue-delta` | `landing queue (delta): 39 checks passed` |
| `landing-queue-recovery` | `landing queue (recovery): 24 checks passed` |
| `landing-queue-deploy` | `landing queue (deploy): 28 checks passed` |
| `landing-queue-ship` | `landing queue (ship): 16 checks passed` |
| `landing-queue-train` | `landing queue (train): 17 checks passed` |
| `landing-queue-lane` | `landing queue (lane): 53 checks passed` |
| | **202** |

A last sweep of the committed code, one row after another at 1-minute load 25 (the machine was at its busiest):
seven rows, `exit=0`, 3.3 / 5.1 / 16.1 / 4.8 / 24.6 / 10.9 / 13.8 s - the slowest row still 24.6 s at load 25, and
the counts 25 + 39 + 24 + 28 + 16 + 17 + 53 = 202.

The appendix lists all 202: its seconds in the old file (the delta since the check before it), its position in the
old file, the row it lives in now, and its name.

## 4. The target: the slowest part, three times

The seven rows in the fast path's pool shape (4 rows at a time), each row run the way `scripts/fast.sh` runs it - a
child bash, the node row, and the row's own detach - timed from launch to its own summary line. These three runs are
on the final code:

| row | run 1 | run 2 | run 3 |
|---|---|---|---|
| `landing-queue` | 2.8 s | 3.0 s | 3.3 s |
| `landing-queue-delta` | 4.2 s | 4.3 s | 5.3 s |
| `landing-queue-deploy` | 3.4 s | 3.9 s | 5.3 s |
| `landing-queue-recovery` | 10.6 s | 10.4 s | 11.2 s |
| `landing-queue-train` | 10.2 s | 9.9 s | 12.4 s |
| `landing-queue-lane` | 12.7 s | 11.9 s | 13.2 s |
| **`landing-queue-ship`** | **20.3 s** | **19.5 s** | **20.9 s** |
| the seven, wall clock | 23.1 s | 22.5 s | 24.2 s |
| 1-min load at the start | 4.8 | 9.4 | 11.7 |

**The load, honestly**: this node ran other sessions' fast paths for most of the session (1-minute load 4.8-19.9), so
no triple has all three starts below 8. What I have at a start below 8, row by row: at load 4.8 the slowest row was
20.3 s; at 7.8 it was 16.2 s; at 7.4 it was 16.5 s; at 6.2 it was 17.9 s. The slowest row measured at any load in
this session is **20.9 s**, and the whole group 24.2 s - a third of the 60 s target, and every row of it.

The row that was one 535 s file is `landing-queue-ship`, the heaviest subject; if another 10 s were ever needed, its
six landings and one stub door run are where to look, not the harness.

Row one after another the seven are ~59 s of work: the split alone would not have reached the target on a busy
machine. What reaches it is both halves - the waits removed (535 s → 59 s), then the rows in parallel (59 s → 23 s).

## 5. What I did not do, and what is still open

**The ship plan came back FULL, not narrow** - and the reason is not this change. `bash scripts/ship-check.sh --plan`
says `an unaccounted change: every row and check runs (*)`, because one of my paths, `scripts/reach-exceptions.tsv`,
is matched by no rule in `scripts/lib/fast-rows.sh` (checked both ways: `bash scripts/required-rows.sh --paths
scripts/reach-exceptions.tsv` answers `*`, and it answered `*` with that file's edit stashed too - the rule was already
that way). So the door proof of this branch will run the whole suite unless someone maps that file; I did not patch
the map, because the mission is test files plus fast.sh wiring and the map decides what every other branch runs.

**What I ran instead**: the same plan with that one path's edit set aside for the length of the run (restored
before committing, and the commit carries it), so the run narrowed the way it would have without it. It ran the 58
Lua rows `scripts/required-rows.sh` demands for the other 11 paths and the 63 check rows `scripts/lib/ship-select.mjs`
derives for them:

```
fast: narrowed by the landing plan: 69 of 457 Lua rows; ...
fast: landing-queue ok ... landing-queue-delta ok ... landing-queue-recovery ok ... landing-queue-deploy ok ...
fast: landing-queue-ship ok ... landing-queue-train ok ... landing-queue-lane ok ...
fast result ok (133 checks, 0 failed, 0 skipped)
fast path ok (133 checks, 0 skipped, 368s)
fast-exit=0
```

That run is what found the detached-run hole in section 2: the seven rows reported `ok (44ms)` ... `ok (52ms)` while
their checks ran on, and fast.sh logged one of them as `LEAK pid ... outlived its row and is stopped`. **That run's
"ok" for those seven rows is therefore not evidence** - the fix for it is committed after it, and the rows were then
verified in the row's own shape (a session ancestor) as section 2 records: real durations, exit 0, and a deliberate
red exiting 1. The amendment's run after the merge (section 6) is the second narrowed run on the fixed code, and it
reports those same rows in real seconds inside the runner (3-22 s) with no `LEAK` line, which is that fix seen at
the door.

**Not run**: the whole suite. The factory runs it.

**Named, not changed**:

- `scripts/test-landing-baseline.mjs` has the same `setsid --fork` detach (its header says it does, "exactly as
  scripts/test-landing-queue.mjs does") and therefore the same false green under a session. It is not one of this
  mission's files; the fix is the same twelve lines and belongs to its owner.
- `q(['release', '--id', grantedId, '--result', 'abandoned', ...])` in the recovery row still passes no `--owner`.
  There it costs nothing (the row it names was made with `acquire --no-wait`, so it is already `refused` and a
  release could not act on it), but the case's comment says "a merge whose OWN landing ended abandoned" while the
  fixture actually leaves it refused. The check passes either way; making the setup match the comment would change
  what it tests, so it is the owner's call, not a silent edit here.
- The three test files this split added live in `scripts/`; `scripts/test-orphans.json` and `scripts/test.sh` were
  checked/updated, but no other inventory of JavaScript rows was touched.

**Pre-existing failures**: none observed. Every row was green in every run of this session: two sequential sweeps of
the seven rows (the first before the split was committed, the last on the committed code), three complete measurement
triples (21 row runs each counted one run at a time), a fourth triple whose third run I stopped reading when it showed
the flaky case the section above fixes, three runs of the train row after that fix, and the narrowed fast path. No
check was skipped. The one red in the session was my own sabotage run, made to prove a detached failure still exits 1. The machine was heavily
loaded by other sessions' fast paths throughout (1-minute load 4.8-19.9), which is why the measurement table carries
the load of every run.

## 6. Amendment 2026-12-01T15:28:40Z: the merge onto origin/main (a5419d9d0)

The planner amended this mission: the queue refused the branch with `merge_conflict in scripts/test-landing-queue.mjs`
against `origin/main` a5419d9d084b, and asked for the merge, a resolution that keeps both sides' intent, the narrow plan
re-run, a commit, and this account. That is what this section is.

**What conflicted, and why it looked so large.** The conflict was structural, not semantic. `git diff ca7dfc9a9
origin/main -- scripts/test-landing-queue.mjs` is six insertions and four deletions in three places - other landings'
work on the same file today, all of it in the ship and re-exec cases. My branch had meanwhile moved 177 of the file's
202 checks into six other rows, leaving 25 checks there, so git had no common text to align: it produced one 571-line
hunk (the whole of main's version against my quarter of it).

**How I resolved it.** I kept my side of that file - it is the lease part, and main's other 177 checks are the six rows
my branch already carries - and put each of main's three changes where the case it changes now lives:

| main's change (a5419d9d0 and the landings before it) | where it went |
|---|---|
| the slow-narrow case's `...one on-lease run (stopped), one door run, nothing after`: `!/(offlease\|static\|door-proof)-tree$/` and `/door-proof-tree$/.test(ran2[1])` | `scripts/test-landing-queue-ship.mjs` (that case's row) |
| the landing-path ship case: `/door-proof-tree$/.test(ranIn[0])`, plus its comment ("Moved again by solo/sqlite-open-helper: the proof runs in its own door-proof-tree, after the static tree is released") | `scripts/test-landing-queue-ship.mjs` |
| the re-exec case's `files` list gains `scripts/lib/sqlite-open.mjs`, with its comment | `scripts/test-landing-queue-lane.mjs` (that case's row) |

Each of main's changed lines is in the tree now, byte for byte (`grep -n 'door-proof\|sqlite-open.mjs'` over the seven
files shows all four lines; `scripts/lib/sqlite-open.mjs` arrived with the merge, and the queue's `QUEUE_CODE_EXTRA`
names it as main wrote it). **Nothing was dropped or duplicated by the resolution**: the count script still answers
`check() call sites: before 200 after 200, dropped 0, added 0, identical multisets: true` against the pre-split file,
and the two rows the resolution touched ran green on the merged tree - `landing queue (ship): 16 checks passed in 23s`,
`landing queue (lane): 53 checks passed in 11s`.

**The plan after the merge**: `bash scripts/ship-check.sh --plan` answers `an unaccounted change: every row and check
runs (*)` / `plan full`, for the same reason as before the merge and not because of it - `scripts/reach-exceptions.tsv`
is matched by no rule in the rows map (section 5). The merge did not change that, so I ran the same narrow equivalent:
`scripts/required-rows.sh` demands **60** Lua rows for this branch's paths now (71 of 459 after the core rows are added)
and `ship-select` derives **66** check rows, and the run is:

```
fast: landing-queue ok (3263ms)          fast: landing-queue-delta ok (4685ms)
fast: landing-queue-recovery ok (10706ms) fast: landing-queue-deploy ok (4068ms)
fast: landing-queue-ship ok (22261ms)     fast: landing-queue-train ok (14016ms)
fast: landing-queue-lane ok (16330ms)
fast result ok (138 checks, 0 failed, 0 skipped)
fast path ok (138 checks, 0 skipped, 643s)
fast-exit=0
```

Two things in that output matter beyond the green: the seven rows now report **real seconds in the runner**
(3-22 s) where the earlier run reported 44-52 ms - the detached-run fix from section 2, seen at the door - and
there is **no `LEAK` line** in the log, where the earlier run had one. The 643 s is the run, not this change:
it rebuilt the binary and the components for the merged tree and ran 66 other subjects' rows at 1-minute load
11-24. The two named skips it prints are inside other subjects' rows (`test-cli-view.lua` without the model-limits
fixture, `test-exec-timeout.lua` whose child could not run under that load); no row was skipped. As before, the
one file's edit was set aside for the length of the run and restored before committing (the commit carries it).

**One more merge, and one environment bug found by it.** `origin/main` moved again after the run (1ec07fec7, three release
commits touching none of this branch's files), so the branch was merged onto it too - no conflict. Re-running the seven
rows from inside a turn then turned six of them red with `land from a worker (WASM_AGENT_IN_TURN=1) is refused`: the
fixture cleared only two of the five markers `scripts/landing-queue.mjs` refuses a land on (`WA_SESSION`,
`WA_MISSION` and `WASM_AGENT_IN_TURN` survived), an environment the runner never meant to hand them - the one-file
suite had the same two deletes, so this was not the split's doing. The fixture now clears all five and the cases that
TEST a marker still set it per call. All seven rows are green on the merged tree: 25 + 39 + 24 + 28 + 16 + 17 + 53 =
**202**. One caveat worth knowing when reading a row's count: without `cargo` on PATH the deploy row takes its own
documented `SKIP` path and reports **18** checks instead of 28 (my first run in this session's shell did, because that
shell had no toolchain on PATH); with `/home/victor/wasm-agent/toolchain/cargo/bin` on PATH it is 28.

The full narrowed run above belongs to `9957cd5d9` + `64d1b0366` (the amendment's merge). The two commits after
it - the second merge and the fixture environment fix - touch only this mission's test files and this report, and on
the tree they leave the seven rows were re-run green one by one (the list just above); the fast path's other 66 check
rows and 71 Lua rows were not re-run for them.

## 7. Amendment 2026-12-02T09:25:31Z (re-sent 09:36:38Z): the rebase onto 73f94e74ea7d, and the prove

Asked: fetch, rebase onto `73f94e74ea7d`, keep both sides' intent, stop and list the paths if anything beyond my own
files conflicts, then prove the mission from the canonical checkout, and report the verdict with the landing-queue
row seconds before and after.

**State on arrival.** My previous turn was killed by the orchestrator mid-rebase. The worktree had an interactive
rebase in progress whose one conflict I had resolved with `--ours` - which in a rebase is MAIN's side, not mine - so
the replayed first commit held main's whole 1546-line file where the split's 116-line lease part belongs. I aborted,
restored the branch tip (`7d90e1a29`) from the reflog, and redid the rebase with the rerere cache disabled: it had
recorded that wrong resolution and replayed it silently as "Staged 'scripts/test-landing-queue.mjs' using previous
resolution".

**The conflict, and whose it was.** One path conflicted on the replay: `scripts/test-landing-queue.mjs`, which is
this mission's own file (the lease part). Nothing outside my own files conflicted, so per the instruction I did not
stop. Resolution: the split stands (that file is the lease part; main's other checks live in the rows beside it), and
main's intent is carried into those rows.

**Why the merge had to be redone as content, not as a merge.** A rebase drops merge commits, and the three edits I had
resolved from main into the parts yesterday lived only inside the merge commit - so the replay lost them (the
`door-proof-tree` checks in `-ship`, `sqlite-open.mjs` in `-lane`'s file list). They are reapplied here, with main's
current text.

**What main put in that file since the split was written** (202 checks when it was split, **209** now), carried as
follows:

| main's addition | where it went |
|---|---|
| THE WORKER IS THE PROVER, jobs 1a-1d, 2 and 3, the slot line, the rounds, the refusals - **27 checks** | new row `scripts/test-landing-queue-prove.mjs`, its block taken verbatim from main |
| the bound that must not measure load became three cases (one bound at a time while it prints; past twice the bound while still printing; stopped for no progress) | `scripts/test-landing-queue-recovery.mjs`, replacing the single case |
| the two `door-proof-tree` cases and their comment | `scripts/test-landing-queue-ship.mjs` |
| the re-exec case's file list gains `sqlite-open.mjs` and `door-slots.mjs` | `scripts/test-landing-queue-lane.mjs` |

**Parity, proved mechanically and not by eye.** A script extracts every `check(...)` statement from main's file and
from the eight rows (paren-balanced, names AND argument text) and compares them both ways:

```
main checks: 209  mine: 209
MISSING (name not in my split): 0
BODY DIFFERS: 0
EXTRA in mine: 0
```

**The rows, all green on the merged tree** (row shape, cargo on PATH; 1-minute load 11-19):

| row | checks | seconds |
|---|---|---|
| `landing-queue` (lease) | 25 | 4 |
| `landing-queue-delta` | 39 | 13 |
| `landing-queue-recovery` | 26 | 48 |
| `landing-queue-deploy` | 28 | 29 |
| `landing-queue-ship` | 16 | 41 |
| `landing-queue-train` | 17 | 44 |
| `landing-queue-lane` | 53 | 35 |
| `landing-queue-prove` | 27 | 7 |
| **total** | **231 executions (209 sites)** | |

The seconds are higher than yesterday's quiet measurements (ship 19.5-20.9 s then) because this node ran several
other fast paths throughout; at load below 8 yesterday the slowest row was 16.2-20.3 s.

**The prove itself**: ```
$ cd /home/victor/wasm-agent/checkout && bash scripts/mission.sh prove landing-queue-test-under-a-minute
landing-queue: prove change/landing-queue-test-under-a-minute: waiting for a prove slot (2 at a time): ...
landing-queue: prove change/landing-queue-test-under-a-minute@35c656b29e67: plan full, running bash scripts/ship-check.sh
               in /home/victor/Work/missions/landing-queue-test-under-a-minute/wt at low priority (prove slot 2 of 2)
fast: lua 463/463 passed (63 excluded: scripts/fast-path.exclude)
fast path FAILED (4 of 657 checks, 0 skipped, 1150s)
ship-check: already red on main, not this branch's: deploy-on-main tz-component
ship-check: confirming 2 name(s): once more alone here and once more on main
ship-check: flaky, not charged: nodes-probe-not-attached nodes-probe-real
ship-check: green in 1479s: no failure this branch adds
landing-queue: prove ...@35c656b29e67: green in 1479s on origin/main 73f94e74ea7d + the branch (plan full); the proof is
               for that tree, so a landing of this branch merges and pushes only (round 1 of 3)
prove-exit=0
```

**Verdict: GREEN.** `green in 1479s`, prove exit 0, proof recorded for tree `35c656b29e67` = origin/main `73f94e74ea7d` + the
branch. The fast path itself was **1150 s for 657 checks** (463/463 Lua rows passed); the other ~330 s is the ship check's
own classification of its reds (below) and the prove's merge. The prove waited ~15 min for a slot first (two other proves
were running; four fast paths shared this node throughout, 1-minute load 11-19), so the command took ~30 min wall clock.

**The four reds, and why none is this branch's:**

| row | first line | disposition |
|---|---|---|
| `tz-component` | `tz-component: no agent-core at .../rust/components/agent-core/target/wasm32-wasip2/release/agent_core.wasm (run bash scripts/build-agent-core.sh)` | **already red on main** - the component was never built in this tree |
| `deploy-on-main` | `test-deploy-on-main: the refusal does not name the on-main rule: deploy: deploying from a CLI turn needs a sentinel supervising the node (wa-sentinel start); none is watching` | **already red on main** - no sentinel runs on this node |
| `nodes-probe-real` | `test-nodes-probe-real: nodes list failed (exit 1): lua error: .../lua/core/memory.lua:440: disk I/O error` | **flaky, not charged** - green when re-run alone |
| `nodes-probe-not-attached` | `test-nodes-probe-not-attached: the probe child printed no answer (exit 1, 100 ms): lua error: .../lua/core/memory.lua:440: disk I/O error` | **flaky, not charged** - green when re-run alone |

The two `disk I/O error` rows came from the machine, not the tree: /tmp holds a 16 G tmpfs and four concurrent proofs
were writing scratch there. Disk was at 3% when I looked a minute later, and the ship check's own confirmation re-run
found them green alone.

**The landing-queue rows in this proof, and before it.** This is the number the mission exists for: in yesterday's door
proofs the queue's evidence was ONE check row, and it cost 530-657 s (13 of 15 proofs; the mission measured 535 s
again this morning). In this proof it is eight rows, run in the fast path's pool:

| row | before (one row) | after (this proof) |
|---|---|---|
| the queue's evidence | **530-657 s**, one `landing-queue` check | — |
| `landing-queue` (lease, owner, tree) | | **3.1 s** |
| `landing-queue-delta` | | **9.1 s** |
| `landing-queue-recovery` | | **32.2 s** |
| `landing-queue-deploy` | | **25.4 s** |
| `landing-queue-ship` | | **33.5 s** |
| `landing-queue-train` | | **40.7 s** |
| `landing-queue-lane` | | **36.0 s** |
| `landing-queue-prove` | | **8.6 s** |
| **what the proof waits for** | 530-657 s, serially, on the lease | **40.7 s** (the slowest row; the eight run 4-wide, and their 188.6 s of work does not add up in front of anything) |

The seconds here are from a node under load 11-19 with four other fast paths running, so they are the pessimistic
reading; at load below 8 the same eight rows were 3-22 s with the slowest at 20.9 s (section 4), and each row is
still one check by name - the count did not shrink, it moved.

**One caveat, measured after the proof.** `origin/main` moved six commits while the proof ran (`7feaee826`, the
release lane's work). None of them touches this change's files - `git diff --name-only <merge-base 73f94e74e>
origin/main` over the eight rows, the fixture, `fast.sh`, `test.sh`, the queue and `docs/LANDING-QUEUE.md` is empty -
so the proof is a proof of "73f94e74e + this branch", which is what it says it is. I did not merge and re-prove: a
merge would instantly invalidate the proof again (main is moving every few minutes while five proves run), and the
queue's own rule covers exactly this case - a proof that main moved under is re-proved OFF the lease for what moved
(job 3), not repeated whole.

## Appendix: all 202 checks (the count before main's second change; the tree now carries 209)

Columns: seconds in the old file (its own delta), cumulative seconds, the row it lives in now, the check.

```
    0.3      0.3  lease    a lander is granted the canonical checkout
    0.1      0.4  lease    the second lander reports its position and the holder
    0.0      0.4  lease    the second lander names the current holder's branch
    0.1      0.4  lease    status names the holder
    0.0      0.4  lease    status reports the waiting lander at position 1
    0.0      0.4  lease    the second lander has not been granted while the first holds
    0.3      0.8  lease    the lease is handed to the waiting lander in order
    0.0      0.8  lease    the handover names the wait
    0.5      1.3  lease    both landers ended cleanly
    0.2      1.4  lease    a killed holder is reclaimed rather than blocking the queue
    0.0      1.4  lease    the reclaim names the pid, the dead process and the free lease
    0.0      1.5  lease    the reclaim is in the durable log, not only in the answer
    0.1      1.5  lease    the queue is free again after the reclaim
    0.1      1.6  delta    a producer can record what its checks proved, keyed by the tree
    0.1      1.7  delta    the proof is a digest over the tree's test inputs
    0.7      2.4  delta    a docs-only upstream move is classified as docs-only
    0.0      2.4  delta    a docs-only upstream move skips the branch suite
    0.0      2.4  delta    the skip is by digest identity, and it says so
    0.0      2.4  delta    the lander exits 0 for a skipped retest (dry run)
    0.7      3.0  delta    a Lua move of upstream forces a retest
    0.0      3.0  delta    and the decision lists the changed input
    0.0      3.0  delta    the forced retest says which class moved
    0.2      3.3  delta    a forced retest lands once its checks pass
    0.0      3.3  delta    the forced retest ran the checks on the merged tree
    0.0      3.3  delta    the landing is on origin/main and read back
    0.0      3.3  delta    a ship never calls the publisher
    0.0      3.3  delta    and its output names no release
    0.1      3.3  delta    the landing row is finished with no release in it
    0.0      3.4  delta    every outcome logs where its seconds went (a phases row)
    0.1      3.4  delta    classify reports the moved paths with their classes
    0.0      3.4  delta    classify says a code move is test-relevant
    0.2      3.7  delta    a landing whose release could not be published still lands
    0.0      3.7  delta    and the publisher is still never called
    0.0      3.7  delta    a land prints no release verdict, its own or the previous landing's
    0.0      3.7  delta    main is the same commit the landing pushed
    0.1      3.7  lease    an unleased dirty canonical checkout is refused
    0.0      3.7  lease    the refusal is named dirty_canonical and names the file
    0.1      3.8  lease    status flags the tree as dirty and lists the files
    0.0      3.8  lease    status names the previous landing with no release in it
    0.0      3.8  lease    and raises no release_uncovered warning for a ship
    0.1      3.8  lease    the same queue accepts the tree once it is clean
    0.2      4.0  recovery the fixture has a decided, unpushed landing merge and no live holder
    0.1      4.1  recovery status reports the unpushed merge without touching it
    0.0      4.1  recovery status did not push anything
    0.1      4.2  recovery the next acquire finishes the dead holder's push
    0.0      4.2  recovery the push is the dead holder's merge, read back
    0.0      4.2  recovery the recovery is recorded with the reason and the commit
    0.1      4.3  recovery a merge nobody decided is rolled back, not pushed
    0.0      4.4  recovery ...and kept on its rescue ref
    0.1      4.5  recovery an unpushable merge is rolled back rather than left blocking the tree
    0.0      4.5  recovery the rollback puts the tree back on origin/main
    0.0      4.5  recovery the rolled-back merge is kept on a rescue ref, never destroyed
    0.0      4.5  recovery the rollback is in the durable log
    0.1      4.6  recovery the fixture holds a row for the branch
    0.1      4.7  recovery status says the merge of an abandoned landing would be rolled back, not pushed
    0.1      4.8  recovery origin/main did not move: an abandoned landing is never pushed by recovery
    0.0      4.8  recovery the canonical tree is back on origin/main
    0.0      4.8  recovery and the merge is kept reachable
    0.2      5.0  deploy   a deploy pin names the landing it waits for
    0.0      5.0  deploy   the pin has not resolved while the landing holds
    0.4      5.5  deploy   the pin ends its own lease and says the canonical tree is free again
    0.0      5.5  deploy   the pin exits 0
    0.1      5.6  deploy   a second pin reports its path and commit
    0.0      5.6  deploy   the pinned tree is detached at exactly the commit
    0.0      5.6  deploy   a landing moved main after the pin
    0.0      5.6  deploy   the pinned build tree still holds the commit it was pinned at
    0.1      5.7  deploy   the pin is recorded as a deploy row, not a landing
    0.1      5.8  deploy   a pin with no harness session succeeds (the sentinel deploy case)
    0.0      5.8  deploy   the machine pin is owned by deploy@, not by a session
    0.2      6.0  deploy   a landing whose components.lock drops graph is refused
    0.0      6.0  deploy   the refusal is named undeployable and quotes the deploy rule it breaks
    0.0      6.0  deploy   the deploy gate names what it refused, check by check
    0.0      6.0  deploy   an undeployable merge is rolled back and nothing is pushed
    0.1      6.1  deploy   the deploy-gate refusal is in the durable log
    0.3      6.4  deploy   a landing that leaves the sentinel lock stale is refused before the push
    0.0      6.4  deploy   the refusal names the workspace whose --locked build would fail
    0.0      6.4  deploy   it says why a deploy of this tree cannot work, in the deploy's own words
    0.0      6.4  deploy   the lock refusal is rolled back too, and main did not move
    0.3      6.7  deploy   the same tree lands once the lock is coherent
    0.0      6.7  deploy   a landing reports the deploy gate per check
    0.1      6.8  deploy   the gate result is recorded, not only printed
    0.0      6.8  deploy   the pinned worktree the pin check made is gone again
    0.3      7.1  deploy   a tree whose compiled-input classifiers disagree is refused
    0.0      7.1  deploy   and the refusal names the paths they disagree about
    0.1      7.3  delta    a preflight runs the branch's checks on the branch's own tree
    0.0      7.3  delta    the preflight names the tree it proved and the digest it recorded
    0.1      7.4  delta    it holds no landing lease while it runs or after it
    0.0      7.4  delta    the proof is recorded for the tree the preflight ran on
    0.0      7.4  delta    no landing row was made or held by a preflight
    0.1      7.5  delta    a landing of that branch reuses the preflight proof instead of rerunning the suite
    0.1      7.6  delta    a preflight whose checks fail exits 1 (the check's result, not a refusal)
    0.0      7.6  delta    and records no proof for a tree it could not verify
    0.0      7.6  delta    a failed preflight left no proof behind
    0.1      7.6  delta    a branch with no worktree is refused by name, not silently checked elsewhere
    0.0      7.6  delta    the refusal says how to make the worktree
    0.0      7.6  deploy   the guard found the deploy's --locked builds to compare against
    0.0      7.6  deploy   the deploy gate covers every workspace scripts/deploy.sh builds --locked
    0.0      7.7  lease    a directory name is refused as an owner
    0.0      7.7  lease    a scratch-directory-shaped id is refused
    0.0      7.8  lease    a uuid the harness does not know is refused
    0.1      7.8  lease    a live session id from the ledger is accepted, with its provenance
    0.1      7.9  lease    the harness marker wins when it is in the environment
    0.0      8.0  lease    an owner that contradicts the harness marker is refused
    0.0      8.0  delta    the shell authority answered
    0.0      8.0  delta    the compiled-inputs classifier agrees with scripts/lib/node-binaries.sh
    0.0      8.0  delta    every document a check reads is classified as able to change a check result
    0.0      8.0  delta    the checked-document list is itself test-relevant
    0.1      8.0  delta    the digest is a fact about the tree, not about the diff (stable across re-reads)
    0.0      8.0  delta    the digest resolves to a tree
    0.0      8.1  lane     a worker session cannot land
    0.0      8.1  lane     the refusal names the marker that made it a worker
    0.0      8.1  lane     and it names the way forward: READY <sha> in the ready file
    0.0      8.1  lane     a refused land leaves the canonical HEAD where it was
    0.0      8.1  lane     and leaves the canonical reflog untouched
    0.0      8.1  lane     WASM_AGENT_SESSION_ID is a worker too
    0.0      8.1  lane     WA_SESSION_ID is a worker too
    0.0      8.2  lane     WA_MISSION is a worker too
    0.0      8.2  lane     WASM_AGENT_IN_TURN=1 is a worker too
    0.0      8.3  lane     a land without the lane token is refused
    0.0      8.3  lane     and the refusal prints the one command that creates it
    0.0      8.3  lane     a world-readable token is refused
    0.1      8.4  lane     a land run from a linked worktree of the canonical checkout is refused
    0.0      8.4  lane     and that refusal still leaves the canonical checkout untouched
    0.0      8.4  lane     a worker cannot measure a baseline in the canonical checkout
    0.0      8.4  lane     and a refused baseline leaves the canonical HEAD where it was
    0.0      8.5  lane     and recording a log stays open to a worker (its refusal, if any, is not the lane's)
    0.1      8.6  lane     a worker may dry-run
    0.0      8.6  lane     the dry run merged and pushed nothing
    0.3      8.9  lane     red at its turn: the revert lands
    0.3      9.2  lane     the fix lands at B
    0.1      9.3  lane     green at its turn: the revert withdraws itself (exit 4)
    0.0      9.3  lane     ...named, with the row and the tip
    0.0      9.3  lane     ...and nothing was merged or pushed
    0.0      9.4  lane     the queue history records it as withdrawn
    0.1      9.5  lane     --rejudge on a branch that is not a health revert is refused
    0.0      9.5  lane     ...before anything merged
    1.9     11.4  lane     B's enqueue does not push A's merge while A's checks run
    0.1     11.5  lane     A is refused by its checks
    0.0     11.5  lane     ...and its refusal proves the rollback
    0.6     12.1  lane     B is granted and lands
    0.0     12.1  lane     B's pushed history does not contain A's merge
    0.0     12.1  lane     ...and B's merge sits directly on the base A started from
    0.3     12.3  lane     a branch that carries a refused landing's merge is refused before its push, by name
    0.0     12.3  lane     ...and origin/main still does not contain A's merge
    0.0     12.3  lane     ...and its rollback is proven
    0.3     12.6  lane     a foreign merge with a reworded subject is still refused, by the queue's own record
    0.0     12.6  lane     ...and origin/main still does not contain it
    0.6     13.3  lane     a waiter whose row was withdrawn exits naming the state, without the lease
   60.5     73.8  lane     ...the next waiter is granted and lands
    0.0     73.8  lane     ...and the withdrawn branch never merges into main
    0.3     74.0  lane     withdraw without evidence is refused
    0.0     74.1  lane     a row that holds the lease is not withdrawn
    0.1     74.2  lane     the verb withdraws a waiting row
    0.0     74.2  lane     ...a second withdrawal is refused by the state
    0.0     74.2  lane     ...and the log names the writer
    0.1     74.4  lane     ...its lander exits naming the state, never granted
    0.0     74.4  lane     ...and the withdrawn branch never merges
   63.1    137.5  recovery checks past the holder bound are stopped and refused as checks_overrun
    0.0    137.5  recovery ...within the bound plus the stop, not the command's 60 s
    0.0    137.5  recovery ...nothing reached main
    0.1    137.6  recovery ...and the phases row counts the checks it spent
    6.0    143.6  recovery a run past its bound under load goes on to twice the bound and lands
    0.1    143.7  recovery ...and the row records it (json)
    0.2    144.0  recovery a free lease with a ship waiting says how long it has idled
    1.0    145.0  ship     (the fixture lands its stub ship check)
    1.2    146.2  ship     a ship whose plan is the whole suite runs it off the lease, before it queues
    0.0    146.2  ship     ...in the off-lease tree, once
    0.0    146.2  ship     ...and lands on that proof with no retest under the lease
    0.1    146.3  ship     ...the proof is a record (json)
    0.3    146.7  ship     status names the off-lease tree and the unaccounted paths
   63.0    209.7  ship     a narrow ship stopped at the bound is proven on its own plan at the door and lands
    0.0    209.7  ship     ...one on-lease run (stopped), one door run, nothing after
    0.0    209.7  ship     ...and it is on main
    0.1    209.8  train    an unknown class is refused by name
    0.4    210.2  train    status puts the later speed landing first, and says each class
   60.5    270.7  train    ...both land
    0.0    270.7  train    ...the speed landing first: the feature merged on top of it
    0.1    270.8  train    ...and the log records each class
   61.8    332.6  train    a train lands every car
    0.0    332.6  train    ...the riders' landers say which train carried them
    0.0    332.6  train    ...the checks ran ONCE, on the three merges
    0.0    332.6  train    ...each car keeps its own merge commit, in queue order
    0.1    332.6  train    ...and each has its own decision record
   62.1    394.7  train    a red train EJECTS the rider its failing name reads (a record, not a refusal)
    0.0    394.7  train    ...and only its own lone run refuses it
    0.0    394.7  train    ...and the rest land
    0.0    394.7  train    ...main has the good cars and not the bad one
   60.8    455.5  train    withdraw on a riding row is refused: it is the train's until it returns
    9.4    464.9  train    a flaky name ejects rider X - never refuses it
    0.0    464.9  train    ...the others land on the train, and X lands alone at its turn
    0.6    465.5  ship     a narrow ship that touches the landing path is proven off the lease before it queues
    0.6    466.1  ship     a narrow ship learns its plan at the door and never waits for the off-lease tree
    0.9    467.1  ship     a whole-suite ship takes the second off-lease tree while the first is busy
    5.3    472.3  ship     ...and the off-lease line is class order: the later speed ship is proven before the earlier feature
    0.3    472.6  ship     a static finding is refused at the door, before the row queues
    0.3    472.9  ship     ...and on the lease the static checks run first: refused before the suite starts
    0.3    473.2  ship     ...and the board says a lease was spent on a static fact
   61.6    534.9  lane     a waiter whose queue code moved on main re-executes before it can grant
    0.0    534.9  lane     ...the grant is made by the new code, on the same row
    0.0    534.9  lane     ...and it lands
    0.0    534.9  lane     ...its ship check ran from the canonical checkout, after the re-exec
    0.3    535.2  lane     a tree whose component-pin gate cannot be run is refused as unknown, not as drift
```
