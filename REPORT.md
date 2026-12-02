# prove-environment-sees-what-health-sees

**Status: ready for read.** The mission worktree is `/home/victor/Work/missions/prove-environment-sees-what-health-sees/wt`
(branch `change/prove-environment-sees-what-health-sees`, base `origin/main` = 7feaee826). Committed locally, not pushed.

## The answer: one difference, and it is WHO starts the run

Both runners run the same `scripts/fast.sh`. The difference is the environment each is LAUNCHED with, and every row
inherits it.

| | main-health (`scripts/main-health.sh`) | a prove (`scripts/landing-queue.mjs` -> `scripts/ship-check.sh`) |
|---|---|---|
| started by | `factory/health-loop.sh` from a supervisor | an ORCHESTRATOR TURN |
| `PATH` | the operator's, `/home/victor/.local/bin` included (`wa` resolves) | `/usr/local/bin:/usr/bin` (no `wa` at all) |
| `WASM_AGENT_IN_TURN` | absent | `1` |
| `WASM_AGENT_PROVENANCE` | absent | `orchestrator` |
| `WASM_AGENT_DB`, `WA_MESH` | absent | the turn's ledger, `WA_MESH=1` |
| `WA_BIN` | unset -> `fast.sh` resolves a build of the tip's own compiled inputs | SET to `/home/victor/.local/bin/wa`, build `81611d2af2f9` - an OLDER commit (`lua/core/build_identity.lua` says v0.1.4, that binary prints v0.1.3) |

Read from the live processes, not inferred: `tr '\0' '\n' < /proc/<pid>/environ` for main-health's run (pid 1855584)
and for a prove's landing queue (pid 1327600) on 02/12 ~07:13-07:33Z.

Two source defects made that inheritance bite, and both are fixed here:

1. **A contract check inherited the caller's whole environment.** The Lua rows have had an allow-list since the
   node-ops round (`scripts/lib/fast-row-exec.sh`, `lua_run`); the `check` rows in `scripts/fast.sh:check_now` got
   nothing. So `WASM_AGENT_IN_TURN=1` reached every check row of a prove, and a row that asks "is this machine a
   worker?" answered YES.
2. **A row that spells `wa` resolved the caller's PATH**, although `WA_BIN` was already exported for rows that read
   it, and `scripts/landing-queue.mjs:checksEnvironment` patched the missing `wa` with `WA_BIN=~/.local/bin/wa` - a
   binary of another commit, which `scripts/lib/fast-binary.sh` honours unconditionally when it is explicit.

## Measured: same tree, same binary, only the environment changed

Tree `73f94e74` (main's own tip), the four rows the brief names, alone, at `nice -n 19`, `WA_FAST_ALONE=1`
(`/tmp/prove-env-measure`, four runs):

| run | environment | binary | landing-baseline | mission-verb | pin-label | wct-query |
|---|---|---|---|---|---|---|
| A | health's | the tip's build (`build 7ffed3fe`, fresh) | pass | pass | pass | pass |
| B | the prove's | the tip's build | pass* | **FAIL** | pass | **FAIL** |
| C | health's | `/home/victor/.local/bin/wa` (build `81611d2a`) | pass | pass | **FAIL** | pass |
| D | the prove's | `/home/victor/.local/bin/wa` | pass* | **FAIL** | **FAIL** | **FAIL** |

\* `landing-baseline` detached itself (`setsid --fork`) because this measurement ran under a `wa` CLI ancestor, and
the row reports the FORK's status (0) instead of the child's. That is its own defect, named at the end of this
report: the row's real verdict under the prove's environment is red, and the variable is isolated below.

`wct-query` in B/D, verbatim: `wct-query: the query answered something unusable: env: 'wa': No such file or directory`
- the same line the prove logged for 9d7227a8. `pin-label` in C/D: `the PRODUCT version, from the tree's VERSION
file: 'v0.1.4' not found in 'wasm-agent v0.1.3 . v81611d2a'` - the stale binary, with health's own environment.

### The variable behind each row, isolated

* `landing-baseline` / `landing-queue`: **`WASM_AGENT_IN_TURN=1`**. Set that one variable on 73f94e74 and the row
  answers `FAIL a landing on a red main passes when it adds no failure: landing-queue: lane_token: landing is the
  orchestrator's: land from a worker (WASM_AGENT_IN_TURN=1) is refused...` - character for character the prove's
  line. With it unset: `landing-baseline: 49 checks passed in 30s`. `WASM_AGENT_PROVENANCE` alone, `WASM_AGENT_DB`
  alone, `WA_MESH=1` alone: all green (each measured, 29-30 s).
* `deploy-on-main` (one of the rows the prove called main's): health PASSES it on 73f94e74; the prove's line is
  `deploy: deploying from a CLI turn needs a sentinel supervising the node` - the same turn marker, one row further.
* `wct-query` / `wct-waiting`: **`PATH` without `wa`**. `env: 'wa': No such file or directory`.
* `pin-label` / `build-info`: **`WA_BIN` naming another commit**. Green under health's environment with the tip's
  binary, red with `/home/victor/.local/bin/wa` and nothing else changed (run C).
* `mission-verb`: red in the prove and red in run B, but NOT reproducible by any single variable set on its own -
  it needs the row environment `fast.sh` builds (a scratch `WASM_AGENT_HOME`, `WA_BIN`, `TMPDIR`) together with the
  prove's. Its line is `the node's word about session 1111... is unknown (node_answer_unreadable)`: the row's `wa`
  child answered from the turn's state, not from the row's own. This is the one row where I report the class, not a
  single variable, and I say so rather than guess.

## The three failures from amendment 2026-12-02T10:32:01Z

Measured on this node, not inferred:

1. **`tz-component`: "no agent-core at <tree>/rust/components/agent-core/target/wasm32-wasip2/release/agent_core.wasm
   (run bash scripts/build-agent-core.sh)"** - an UNTRACKED BUILD OUTPUT that lives in one tree and not another, and
   nothing in the fast path builds it. Checked directly: `~/.wasm-agent/main-health/tree` HAS
   `rust/components/agent-core/target/wasm32-wasip2/release/agent_core.wasm`; a fresh `git worktree` - the mission's
   own tree, the prove's `ship-base`, and `wait-accepts-every-timeout-name`'s tree - has none. main-health's tree is a
   STABLE path reused since 30/11, so it accumulated the artifact; a prove's or a worker's tree is fresh, so it can
   never have it. health's record for 73f94e74 says `tz-component pass`, and its tree is the one with the file. The
   ONE difference: **tree state, not environment** - a build output no checkout starts with. The honest fix is the
   row's own (build it, or `SKIP test-tz-component: no agent-core (run bash scripts/build-agent-core.sh)` like every
   other artifact-dependent row); I did not change that row, because loosening it is not mine to do.
2. **`memory-setup-once`: "never holds the write lock 1000 ms or more (longest 1003 ms)"** - 3 ms over a 1000 ms
   bound while 12 component builds ran. NOT an environment difference between the two runners: main-health's own
   record for 73f94e74 is `memory-setup-once fail` ("longest 1604 ms"). The two environments AGREE on this row; the
   bound is a fixed millisecond constant that does not read the load (`scripts/lib/fast-row-exec.sh` scales a row's
   *budget* by load, not a row's *assertion*).
3. **`deploy-on-main`: "deploy: deploying from a CLI turn needs a sentinel supervising the node (wa-sentinel start);
   none is watching"** - the TURN MARKER again, exactly as in (1) of the mission's own list: the row asserts the
   on-main refusal and is answered by the turn refusal first. health PASSES it on the same commit. `WASM_AGENT_IN_TURN`
   now never reaches a check row, so this is fixed at the same source as `landing-baseline`.

So: 1 is tree state, 2 is a load-sensitive bound the two environments share (and both call red on that sha), 3 is the
one environment difference this mission fixes.

## What changed

1. **`scripts/lib/fast-row-exec.sh`** - `wa_row_unset_flags`: the Lua rows' allow-list, moved out of `lua_run` so it
   has ONE definition and both kinds of row use it (every `WASM_AGENT_*`/`WA_MESH*` this process carries, except the
   five the runner sets).
2. **`scripts/fast.sh`**
   * `check_now` wraps every contract check in `env -u ...` with that allow-list: a check row gets the runner's
     environment, never the caller's turn.
   * after the binary is resolved, a directory holding this run's `wa` goes FIRST on `PATH`, so a row that spells
     `wa` runs the binary this run proved - in health and in a prove alike (`fast: a row that runs wa runs this run's
     binary: <dir> -> <bin>`).
   * registers `check prove-environment bash scripts/test-prove-environment.sh`.
3. **`scripts/landing-queue.mjs`** - `checksEnvironment` no longer invents a `WA_BIN` from another commit; the runner
   resolves (and builds when it must) the tree's own binary exactly as main-health does, and refuses by name when it
   cannot (which the queue answers as an environment verdict, never as a code verdict).
4. **`scripts/lib/main-red-attribution.sh`** (new) - `wa_health_row_state <record> <commit> <row>` -> `green` |
   `red` | `unknown`. HEALTH OWNS "RED ON MAIN"; a prove only reads it. A record about another commit, or a missing
   record, is `unknown` (unknown is not yes).
5. **`scripts/ship-check.sh`** - the "already red on main" leg asks that reader for every name it shares with the
   base tree. A name health calls GREEN on the same commit is no longer written to `items.tsv` as `main-red`: it is
   written as `environment`, printed as
   `SHIP-FAIL <name> (environment differs: red in this prove, GREEN in main-health on <sha>)`, and the prove ends
   `exit 3` ("the machine could not run the checks") - the queue's `environment_blocked` path (`shipOutcome`), never
   a charge against the mission and never a silent pass. Names health also calls red, or where health's record is
   about another commit, keep today's behaviour exactly.
6. **`scripts/test-prove-environment.sh`** (new row): two runs of a small row set in the same tree with the same
   binary, differing only in the environment (health's vs the prove's), asserting the verdict per row is identical
   and green; plus the record reader and the call sites it protects.

## Verified (after the change)

* The same mechanism, through the real runner, in this tree, with the same binary (`build 7ffed3fe`), rows alone at
  `nice -n 19`: **health-shaped run: mission-verb, pin-label, wct-query, the probe row and live-home-guard all pass
  (383 s cold)**; **prove-shaped run (`PATH=/usr/local/bin:/usr/bin WASM_AGENT_IN_TURN=1
  WASM_AGENT_PROVENANCE=orchestrator`): the same rows all pass (352 s)**, and its log carries
  `fast: a row that runs wa runs this run's binary: <run>/row-bin -> .../release/wa`.
* `scripts/test-prove-environment.sh` in this tree: **19 checks, all ok, 61 s** (warm component cache).
* The same test file against **base 73f94e74** (its own `fast.sh`, no fix): **exit 1**, and the failing line is the
  prove's own words - `FAIL - a prove grades mission-verb green: FAIL mission-verb (exit 1): mission-verb FAILED: the
  refusal says why it matters: 'second writer' not in: {...}`. So the row fails on the base and passes with the fix.
* Rows next to the change, all green: `scripts/test-fast-skip-count.sh`, `scripts/test-fast-row-cleared.sh` (2 cases),
  `scripts/test-build-status.lua` (allow-list), `scripts/test-ship-check.mjs` (25 checks), `scripts/test-fast-binary.mjs`
  (36 checks), `scripts/test-low-priority.sh`.
* The test's own row set: `mission-verb wct-query`, plus `pin-label` when `WA_BIN` names the binary (inside a fast run
  it always does). `landing-baseline`/`landing-queue` are deliberately not in the default set - see the detach defect.

## Not done / what I could not verify

* I did not run a whole prove (the brief forbids it) and I did not run the whole suite. Rows were run alone, at low
  priority.
* `landing-baseline`'s `setsid --fork` detach reports the fork's status, so under a `wa` ancestor that row is a
  false green whatever its real result. Measured here (61 ms "pass" in run A, 42 ms in B) and NOT fixed - it is a
  row defect of its own, and fixing it here would have changed the thing I was measuring.
* The `tz-component` artifact and `memory-setup-once`'s fixed 1000 ms bound are named, not changed.
* `mission-verb`'s single variable is not isolated (see above); its red is reproduced by the row environment and
  fixed by the same change, but I have not proved which variable of the combination is the one.

