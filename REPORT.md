# every-proof-leaves-a-record — report (02/12)

Status: **rows green alone, committed — ready to prove**. Nothing landed, nothing pushed, no prove run.

Branch `change/every-proof-leaves-a-record`, tip `ebd8993f2` (merge of `origin/main` `a81b18c1a` into it).

## 0. Re-measured first: what a proof already recorded, and where

| store | what it already held per proof | gap |
|---|---|---|
| queue sqlite `log` (`.git/wa-landing-queue/queue.sqlite`) | one row per round (`worker-proven`, `worker-refused`, `worker-conflict`, `worker-unknown`, `offlease-proven`, `offlease-refused`) with branch, tip, merged tree, base, seconds, plan line, charged names, digest | no start/end times, no split of the seconds, no selection counts, no verdict for a killed proof, nothing about load or slot |
| `.git/wa-factory/items.tsv` | the check's own items: `main-red`, `flaky`, `suite-budget`, `stalled`, `reverted`, `environment` — i.e. *what a run did* | nothing per proof as a whole |
| `prove-slots/slot-N.json` | branch, pid, since (a holder fact for the liveness probe) | deleted on release; a killed proof left nothing |
| `prove-*.log`, `prove-phases-*.json`, `prove-failed-*.tsv` | the whole run's output, the check's phase seconds, the charged names | the fast result file (the only place checks-seconds and Lua-row-seconds are told apart) was written into ship-check's temp dir and deleted |
| `landing-queue status` | "last proof N s", "worker proofs (24 h): N proven, M red round(s)", the lease seconds | no per-proof numbers, no comparison window |

So the owner is `items.tsv` (per-run facts the check and the runner already append) plus the slot file
(the holder fact) — and this ship adds **a new kind of line** to that store, not a second one.

## 1. One line per proof

`scripts/lib/proof-records.mjs` (new, pure):

* `parseProofLog(text)` — the check's and the runner's own lines: the narrowing and the request/reason it printed,
  `N of M Lua rows`, `N of M checks`, the names classified `already red on main` / `flaky`, the charged
  `SHIP-FAIL` names, the build-times block (recorded compiles), the runner's verdict line.
* `runSplit(result)` — the runner's own result file (`scripts/fast-result.mjs`): seconds of **checks** against
  seconds of **Lua rows**, the wall clock, the failing names, the binary's commit.
* `buildProofRecord(...)`, `proofRecordLine(...)`, `proofRecords(text)` — the record and its line:
  `mission, branch, branch_path, sha, base, diff_base, started_at, ended_at, seconds, verdict, why, red[], own_row[],`
  `classified[], narrowed, narrow_request_or_reason, rows_selected/rows_total, checks_selected/checks_total,`
  `phases{select,run,main,confirm}, run{wall_s,lua_ms,lua_rows,checks_ms,checks,compiles_s,red,commit,verdict_line},`
  `slot, load, retest, retest_from, log`.
* `ownRowsNotJudged(record, ownRows)` — Fable's rule as a pure function.
* `proofWindows`, `proofStatusLine`, `proofTableRows`, `proofTableLine` — the two windows and the table.

`scripts/landing-queue.mjs`:

* `writeProofRecord` — one `proof` line into `<git dir>/wa-factory/items.tsv` (`WA_PROOF_RECORDS` names another
  path). **A write that fails is one stderr line naming the file; the verdict and the exit code are unchanged.**
* `prove` writes it at **every** end: green, red, own-row-red, merge conflict (`red`, `why: merge conflict, no row
  ran`), tree moved under the run (`died`), the machine refusing (`died`), and it records the start (clock, slot,
  load, tree, base, retest) into the slot file, which is the started record.
* `reclaimProveStarts` — the next reader (every `prove`, every `status`, `history --proves`) turns a started record
  whose pid is gone into a `died` line (`no end record: pid N is gone`) and clears it, after re-reading it so a slot
  taken in between is never deleted. It takes no lease and runs nothing.
* `offLeaseProof` and `doorProof` write the same line (they are proofs too).
* `status` gained one line; `history --proves [--limit N]` prints the table.

`scripts/ship-check.sh`: **one line** — the run's own fast result file is copied to the path the caller names in
`WA_SHIP_RESULT` before the temp dir goes (the split of the seconds exists nowhere else).

## 2. Status

```
landing-queue: proofs (24 h): 2 (24 h before: 2); median 300 s (24 h before: 1000 s); worst 300 s (24 h before: 1000 s); narrowed 100% (24 h before: 0%); died 1 (24 h before: 0) - RED; retests 0 (24 h before: 0); red on an own unjudged row 0 (24 h before: 0)
```

Both windows are always printed: a line that hid the second one when the numbers matched could not answer "is it
faster than yesterday". `status --json` carries the same numbers under `proofs`. The table verb:

```
node scripts/landing-queue.mjs history --proves --limit 10
```

## 3. Fable's rule, in the prover

A row THIS branch's own diff adds or touches (`scripts/required-rows.sh` for the branch's diff, plus every changed
path that is itself a row) that the check classified `already red on main` or `flaky` makes the proof **red** —
`why: own row not judged`, `own_row: [...]`, the row named in the line and in the record. Rows the diff does not touch
keep today's classification. A red-on-own-row proof records **no** `recordProof`, so the landing cannot skip its
retest on it, and it counts as a spent round. The map is only asked when this run classified a name at all.

Coordinate, not duplicate: the other mission owns *who may write "red on main"*. This one only **reads** what it wrote
(`items.tsv`, kinds `main-red` and `flaky`) and never asks `ship-check.sh` to reclassify anything. The classifier
itself is untouched.

### Files the other mission (`prove-environment-sees-what-health-sees`) also touches

| file | its change | mine |
|---|---|---|
| `scripts/ship-check.sh` | the header's `. lib/main-red-attribution.sh`, the main-red loop and the `environment` exit 3 | the header's `WA_SHIP_RESULT` doc line and one `cp` after the primary run (a different hunk, ~90 lines away) |
| `scripts/landing-queue.mjs` | `checksEnvironment()` stops picking a `WA_BIN` from another commit | prove/status/history/offlease/door: the record, the reader, the status line, the table |
| `scripts/fast.sh` | the row environment (`wa_row_unset_flags`, the `wa` on PATH) and one `check` line | one `check proof-records` line |
| `scripts/lib/*` | new `main-red-attribution.sh` | new `proof-records.mjs` |

## 4. The tests that fail on the base

`scripts/test-proof-records.mjs` (new check row, registered in `scripts/fast.sh`), 24 checks on a real repository
with real processes and a stub ship-check that prints what the real check prints and leaves what a live run leaves:

1. a green prove leaves exactly one record — green, with its sha/base, clock, slot, load, `rows 1/140`,
   `checks 1/160`, phases, and `checks_ms 9000` against `lua_ms 21000` plus `compiles_s 3.5`;
2. a red prove leaves exactly one record, red, naming the first red row;
3. a prove killed inside its run writes no record of its own — the next `status` writes it: `died`, naming the dead
   pid, with the tree and the base from the started record, and the started record is cleared (never recorded twice);
4. an unwritable record path (`WA_PROOF_RECORDS=/proc/...`) leaves the verdict and the exit code alone and says so
   once on stderr;
5. a row the branch's own diff adds, classified `already red on main`, is not green: the prove exits 1 naming the row,
   the record says `red` / `own row not judged` / the row, and no `worker-proven` row is written;
6. status prints the two windows from a fixture of records (and in `--json`), and `history --proves` prints the
   table newest-first.

On the base: `cd /tmp/base-proof && node scripts/test-proof-records.mjs` → `ERR_MODULE_NOT_FOUND`
(`scripts/lib/proof-records.mjs` does not exist on origin/main), and `git show origin/main:scripts/landing-queue.mjs`
has no proof record at all. This is a new subject, so there is no pre-existing failure to name.

## 5. What I ran, and what I could not

Run alone, on this node, with the load read first (amendment 2026-12-02T11:19:58Z):

| row | result |
|---|---|
| `node scripts/test-proof-records.mjs` | **24/24 checks pass** (before the merge, and again after the merge onto `a81b18c1a`) |
| `node scripts/test-door-slots.mjs` | 9 checks pass |
| `bash scripts/test-factory-health.sh` | 46 checks pass |
| `node scripts/test-landing-queue-prove.mjs` | **27/27 checks pass in 6 s** (after the merge; the prove fixture, now its own row) |
| `node scripts/test-landing-queue-ship.mjs` | **16/16 checks pass** (the off-lease and door proofs I also touched) |
| `node scripts/test-ship-check.mjs` | **25/25 checks pass** (I edited `scripts/ship-check.sh`) |
| `node scripts/test-landing-baseline.mjs` | 49/49 pass **only with `WASM_AGENT_IN_TURN` and `WASM_AGENT_PROVENANCE` unset**; under them it stops at "a landing on a red main passes when it adds no failure" with `lane_token: landing is the orchestrator's: land from a worker (WASM_AGENT_IN_TURN=1) is refused`. That is this session's environment, not this change: the row `land`s, and a worker may not. It is exactly what mission `prove-environment-sees-what-health-sees` fixes (`wa_row_unset_flags`), and `fast.sh` unsets those flags for every row there. Named here so nobody reads it as this ship's red. |

Not run, and why: the whole suite, `ship-check.sh`, any prove — this mission is write-only and ends at
"ready to prove". The `WA_SHIP_RESULT` copy in `scripts/ship-check.sh` is verified by `bash -n` and by reading; only a
live prove exercises it end to end (my row's stub writes the same artifact, so the record's parsing of it is
measured, and the copy itself is not).

### The merge, and why the row moved

`origin/main` moved 12 commits while I worked, including #315 (`landing-queue-test-under-a-minute`), which **split
`scripts/test-landing-queue.mjs` into row files**. My changes never touched that file, so the merge was clean except
for two hunks: `scripts/fast.sh` (my one `check` line, now placed after main's `check landing-queue-prove`, both kept)
and `REPORT.md` (main carries the landed mission's report; this file replaces it, as every landed report has).
The regression row for my change is therefore `scripts/test-landing-queue-prove.mjs` (the prove fixture) plus
`scripts/test-landing-queue-ship.mjs` (the door and off-lease proofs), not the old single file.

## 6. Amendments acted on

* **2026-12-02T11:19:58Z** (planner, Fable's load steer): the 1-minute load was read before every row and the row
tests waited in one long foreground call while it was above 12. **One breach, named:** `scripts/test-proof-records.mjs`
was started in the same call that read the load, and the load was 14.4 while it ran (a 40 s row, green). After that
every row was started only at or below 12.

## 7. What is still open

* The `WA_SHIP_RESULT` copy in `scripts/ship-check.sh` is not exercised by any row (only a live prove runs the real
  check). `scripts/test-ship-check.mjs` covers the rest of that file and is green.
* Nothing else: every row above is green alone, on this tip.
