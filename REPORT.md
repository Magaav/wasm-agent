# Contract checks are rows

Mission `contract-checks-are-rows`, 02/12. Worktree `/home/victor/Work/missions/contract-checks-are-rows/wt`,
branch `change/contract-checks-are-rows`, base **origin/main 73f94e74e**. Nothing was pushed.

## What was measured, and why this is worth a ship

`landing-queue` is one `check` line in `scripts/fast.sh`. In the 18 door proofs on disk
(`.git/wa-landing-queue/door-proof-*.log`) it has a record in 14 of them: **median 548.0 s, max 657.2 s**. It ran for
a ship that had changed one Lua path because `scripts/test-landing-queue.mjs` MENTIONS that path - the ship
selector's "the check's script names the changed path" rule - which is a dependency on a string, not on the code the
check tests. The eleven queue checks together are the only ones in that file whose test drives a whole landing.

## What changed

| file | change |
| --- | --- |
| `scripts/lib/fast-rows.sh` | the check rules: `wa_fast_core_checks` (the named never-dropped core), `wa_fast_check_map` (`<checks>|<paths>|<why>`), `wa_fast_check_imports` (what those paths import, derived), `wa_fast_check_script` (a check's own script, read from the runner), `wa_fast_checks_for` (the selection: `run`/`skip` per check, with the reason), `wa_fast_ruled_checks`, `wa_fast_unruled_checks` (the remainder that still runs every time), `wa_fast_changed_paths` (the one reader of the diff). The header now says what is true instead of "not narrowable at all". |
| `scripts/fast.sh` | one guard in `check_now` (a `skip` in the selection means NOT RUN, printed by name, not counted as ran/passed/skipped - exactly like a check `WA_FAST_CHECKS` does not name); the selection is made once, in the narrowed block, where `WA_FAST_ROWS` is honoured; the stale "Seconds, self-contained" comment (it sat over `discrimination` and described a 548 s check) now belongs to the queue checks and says what they cost. |
| `scripts/lib/ship-select.mjs` | a check that is a row is decided by the runner's table, not by a mention: `CORE` is read from `wa_fast_core_checks` instead of kept here, `checkRules()` asks `wa_fast_checks_for`, and a ruled check is not selected or dropped by the naming/area rules. A tree that cannot answer runs every check. |
| `scripts/required-rows.sh` | reads the diff through `wa_fast_changed_paths` (the same function `scripts/fast.sh` asks), so the rows and the checks of a narrowed run cannot disagree about what changed. Messages and exits are unchanged. |
| `scripts/lib/fast-rows.sh` (reach) | `scripts/lib/fast-rows.sh` is no longer counted as a *user* of a path: the tables NAME paths as data, and counting that made every mapped path "used by the runner" - i.e. the whole suite. |
| `scripts/test-fast-rows.sh` | the new rows (section 9): the three the mission asks for, plus the partition, the import closure, the shipped guard, and the selector agreeing with the table. |
| `scripts/test-fast-skip-count.sh` | one line: it evals the shipped `check_now`, so `WA_FAST_CHECK_SELECTION` is unset beside `WA_FAST_CHECKS` (the same fix #217 needed). |
| `lua/core/land.lua`, `docs/LAND.md` | the two places that still said "no contract check can be narrowed" now say what is true. |

One owner: the table lives in `scripts/lib/fast-rows.sh`, beside the row map and the row inventory; `scripts/fast.sh`
enforces it and `scripts/lib/ship-select.mjs` asks it. `scripts/test-fast-rows.sh` judges both lists against the
runner (`wa_fast_check_script`), so a ruled name the runner does not have fails by name. Nothing of
`~/Work/missions/suite-row-table` is duplicated: its ship changed one other line of `scripts/fast.sh` (a
`check suite-table` line, not present in this base), and this diff touches no line of that area.

## The fast-path plan of ONE narrow ship, before and after

A ship that changed `lua/core/agent.lua` and nothing else. Checks: the base selector against the branch's, both on
this tree's `scripts/fast.sh`; "s" is the median of that check's own records (door proofs first, else the landing
`checks-*.log`s). Rows: `scripts/required-rows.sh --paths lua/core/agent.lua` = 94 Lua rows + 32 never-dropped core
rows = **126 row slots**, identical before and after - this mission changes which CHECKS a diff reaches, not which
rows.

| | before (origin/main) | after (branch) |
| --- | --- | --- |
| checks selected | 14 | 15 |
| &nbsp;&nbsp;`landing-queue` | **548.0 s** (max 657.2, 14 records) | not run |
| &nbsp;&nbsp;`esc-stops-pty` | 44.3 s | 44.3 s |
| &nbsp;&nbsp;`required-rows` | 34.5 s | 34.5 s |
| &nbsp;&nbsp;`diff-card-pty` | 14.6 s | 14.6 s |
| &nbsp;&nbsp;`esc-stop-confirmed-late` | 4.8 s | 4.8 s |
| &nbsp;&nbsp;`land-signing` | 2.8 s | 2.8 s |
| &nbsp;&nbsp;`orphan-tests` | 2.7 s | 2.7 s |
| &nbsp;&nbsp;`cli-help` | 2.2 s | 2.2 s |
| &nbsp;&nbsp;`run-logged-once` | 2.1 s | 2.1 s |
| &nbsp;&nbsp;`fast-rows` | 1.7 s | 1.7 s |
| &nbsp;&nbsp;`instructions` | 1.6 s | 1.6 s |
| &nbsp;&nbsp;`fast-binary` (the runner's core, the selector's old list did not have it) | not run | 0.7 s |
| &nbsp;&nbsp;`prompt-docs` | 0.1 s | 0.1 s |
| &nbsp;&nbsp;`fast-result` | 0.1 s | 0.1 s |
| &nbsp;&nbsp;`features-registry` | 0.0 s | 0.0 s |
| &nbsp;&nbsp;`scratch-home` (same: the runner's core) | not run | 0.0 s |
| **sum of the records** | **659.7 s (11.0 min)** | **112.4 s (1.9 min)** |

The saving is 547.3 s - 9.1 of the 11 minutes - for that ship, and one row is added: the two core checks the ship
selector's own list had forgotten (`fast-binary` 0.7 s, `scratch-home` 0.0 s).

No hole was opened. The same comparison for a ship that touches the queue (checks selected / of the eleven queue
checks):

| changed path | before | after |
| --- | --- | --- |
| `scripts/landing-queue.mjs` | 46 / **10** (`sqlite-lease` missing) | 47 / **11** |
| `scripts/mission.sh` | 10 / **0** | 23 / **11** |
| `lua/core/land.lua` | 10 / 0 | 12 / 0 |
| `docs/LAND.md` | 6 / 0 | 8 / 0 |

So the rule is both narrower where it was wrong (a path a test file mentions) and WIDER where the selector was
blind (the queue's own modules, `scripts/mission.sh`, `sqlite-lease`, and a check's own script).

## The tests (each one runs on base and on the branch)

They are new rows inside `scripts/test-fast-rows.sh` (section 9, `bash scripts/test-fast-rows.sh`, ~4 s, no node, no
cargo, no build).

* **branch**: `fast-rows ok (62 checks)`, exit 0.
* **base 73f94e74e**, in a detached worktree of the base with this test file copied in (the code is base, the test is
  mine): **exit 1** - `scripts/test-fast-rows.sh: line 271: wa_fast_core_checks: command not found` then
  `fast-rows FAILED: wa_fast_core_checks names nothing: the never-dropped core of the checks is empty`.

Which row proves what, and what it means on base:

| the mission's test | the row | base 73f94e74e |
| --- | --- | --- |
| The plan of a 1-path Lua ship has no landing-queue/queue-* check | `plan_lua` + `queue_ran` (nothing in `wa_fast_checks_for lua/core/agent.lua` runs one of the eleven; every one of them is a `skip` line with its reason, not a silent hole) + the same question through `scripts/lib/ship-select.mjs` | FAILS, and by substance. On base 73f94e74e's own tree: `node scripts/lib/ship-select.mjs --fast scripts/fast.sh --paths lua/core/agent.lua` = **"13 of 187 checks"**, and its second line is `landing-queue: scripts/test-landing-queue.mjs names lua/core/agent.lua`. |
| The plan of a ship touching `scripts/landing-queue.mjs` has all of them | six paths (the door, its modules, the queue modules, door-slots, an import that no rule names, `scripts/mission.sh`), all eleven each; plus the selector's own answer for that path (11 of 11) | FAILS on the missing function (there is no table to ask); by substance the base plans **10 of 11** for that path - `sqlite-lease` is not selected at all - so the row is both a guard that the narrowing lost nothing and one real gap it closes |
| The full run has all of them, and the core is in every plan | the SHIPPED guard read out of `scripts/fast.sh` and evaluated: `skip` drops, `run` runs, a name with no line runs, and with no selection at all every check runs; the core is asserted in the plan of a document, a Lua path, a queue path and a check's own script | FAILS on the missing function; the substance (a full run executes everything) is true on base by construction, and the row is what keeps it true |

Other rows run for this diff (each one row, not a suite): `bash scripts/test-required-rows.sh` (26 checks, ok),
`node scripts/test-ship-check.mjs` (25 checks, ok), `bash scripts/test-fast-skip-count.sh` (ok).

## What I ran, and what I did not

**Ran**: the four rows above; `bash -n` on every shell file touched; the check-selection block of `scripts/fast.sh`
extracted from the shipped file and evaluated in its three modes (narrowed, `WA_FAST_ALONE=1`, unreadable diff);
`node --check` on `ship-select.mjs`. Nothing else: **no `bash scripts/fast.sh`, no `scripts/ship-check.sh`, no
suite run** - the orchestrator measures the real seconds in the proof.

`lua/core/land.lua`'s change is one string constant (the gate's retry note): it is syntax-checked (`loadfile`) and
no row asserts that string (grepped: only `land.lua` itself carries it), but the land rows were NOT run here.

**Did not verify**: the effect inside a real fast-path run (a check that prints `NOT RUN` in a live run, and the
run's totals with it). The paths that lead there are covered by the rows above and by the extracted guard, but no
run of this branch has printed that line yet. This branch's own ship will: its diff includes
`scripts/lib/ship-select.mjs`, which `scripts/landing-queue.mjs` imports, so the queue rule reaches all eleven
checks here and they RUN in this proof (measured on the tree: `wa_fast_checks_for` answers `run` for all eleven).

## Amendments

* **02/12 09:52:51Z** - acted on: the rule's paths now carry `scripts/canonical-checkout*.sh` and
  `scripts/lib/canonical-checkout*.sh` (the ship spells the owner `scripts/lib/canonical-checkout.sh` in its own
  commit 07d48054f; both spellings are covered), so `lander-fast-forwards-behind` is reached by the queue rule and by
  its own script as soon as it exists. **Not acted on, with the reason**: the check NAME `lander-fast-forwards-behind`
  is not in this base (`scripts/fast.sh` here has no such line, and `scripts/test-lander-fast-forwards-behind.mjs`
  does not exist), and `scripts/test-fast-rows.sh` fails by name on a ruled check the runner does not have - so
  adding it here would land a red row. The ship that lands second adds the one name to the map; the map carries that
  instruction where the name goes, and the row is what enforces it.

## What is still unconditional, and the trade this makes

* **167 of the 186 checks still run on every narrowed run** (`wa_fast_unruled_checks` prints them). Only the queue's
eleven are rows so far; the mechanism is one line per check there, and the remainder is now a list a reader can walk
instead of a memory.
* **A change to `scripts/fast.sh` itself no longer selects the queue checks.** The ship selector's area rule said
`scripts/(landing-queue|fast|required-rows|ship-check)*` -> `landing-|queue-`, and for a ruled check that area is no
longer consulted (the rule is the answer). This is deliberate - the brief's boundary is the queue's own code and
what it imports - and it is what makes this branch's own ship affordable. `scripts/test-landing-queue.mjs` stubs
`scripts/fast.sh` and `scripts/ship-check.sh` (it writes fixtures for them), so it does not test the real runner; a
runner change is still covered by the rows that read it and by main-health's whole suite on every landing.
* **A skipped check is not counted at all** (not ran, not passed, not skipped) and is printed by name, exactly like a
check `WA_FAST_CHECKS` does not name. The run's verdict, its failure list and every consumer of
`WA_FAST_RESULT` are unchanged.
* **`wa_fast_changed_paths` reads the diff twice per narrowed run** (once for the rows, once for the checks).
Same function, same base, ~30 ms; a cache would be a second owner of the answer, so there is none.
