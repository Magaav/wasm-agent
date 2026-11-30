# rows-that-render - a narrowed run gains the rows that RENDER what it changed

Mission: rows-that-render (branch `change/rows-that-render`, base 51b63d9a). Every claim below cites the commit
that implements it.

## 1. What was measured first, and which premises of the brief were stale

- The brief names `rust/wa-tui` as the transcript/view code. **That crate does not exist in this tree**: the
  terminal and transcript renderer is `rust/wa-term` (`rust/wa-term/src/transcript.rs`), and the Lua side the
  rows draw with is `lua/core/cli_view.lua` (plus `lua/core/codemode_block.lua` and `lua/core/run_stream.lua`).
  The map is built against the two that exist.
- `_orch/bisect-reds.out` reproduces the brief's bisect exactly: `cli-flow`, `raw-view-stream` and `run-live`
  turn red at b79da519 (change/chat-view-round-2), `land-until` at dc2a60ce (change/features-never-break-silently)
  and `turn-signal` at 793d910f (change/tool-args-honest-and-same-on-peers).
- The row that went red and the row the planner chose are not the same question. Measured on b79da519's own
  diff, restricted to its `lua/` + `scripts/lib/` paths: the planner's naming rule (the real
  `lua/core/land.lua` `M.gate_rows`, run through a throwaway harness with the node's own host) requests 168
  rows, and `scripts/test-cli-flow.lua` is **not among them** - it draws the transcript through
  `scripts/replay-events.lua`, which dofiles `lua/core/cli_view.lua` one hop away, and its own text never says
  `lua/core/cli_view.lua`. 168 rows, minus the one that mattered.
- The old planner only runs its naming scan for `lua/*.lua` paths (`lua/core/land.lua:1477`,
  `path:match("^lua/.+%.lua$")`), so a changed `scripts/*` path pulls only itself. The new rule (3246688a)
  applies the naming scan to every changed path.

## 2. Item 1 - the map (`scripts/lib/fast-rows.sh`)

`wa_fast_row_map` (3246688a) is 14 rules of `<patterns>|<link>|<rows>|<why>`; `wa_fast_row_map_rules <path>`
matches one path against them; `wa_fast_required_rows <path>...` (3246688a) is the answer. The areas, and the
rows each one requires:

| area | rows | link |
|---|---|---|
| `lua/core/cli_view.lua` (the transcript the CLI prints) | cli-flow, raw-view-stream, run-live, cli-view, twin-render, markdown, tool-progress, script-writes-show-diff | - |
| `rust/wa-term/*` (the shipped renderer) | the same three plus cli-view, twin-render, markdown, codemode-blocks, cli-resize, keybindings, opening, hotreload, cli-wake-row | `mirror:lua/core/cli_view.lua` |
| `lua/core/codemode_block.lua`, `lua/core/run_stream.lua`, `scripts/replay-events.lua` | the rows that draw a streamed script / decode it / replay through the double | - |
| `lua/core/tools.lua` (the dispatch), `lua/core/tool_*.lua`, `lua/core/server.lua` | turn-signal, remote-pending, codemode-pending, tool-args-parity, tool-arguments, file-tool-node, node-dispatch-wiring, tool-schema-fidelity, served-binding-control, tool-call-projection | - |
| `lua/core/federation.lua` | federation, mcp-share, mcp-command, remote-field-support, whatsapp-one-surface, node-dispatch-wiring | - |
| `lua/core/feature_*.lua`, `lua/core/features*.lua`, `lua/core/canaries/*`, `config/features/*` | feature-canary, feature-health, feature-notice, land-canary-step, land-until, features-defaults, features-gate | `via:lua/core/land.lua` |
| `lua/core/land.lua`, `scripts/lib/land-*.lua`, `scripts/lib/land*.mjs` | the 25 land rows (plan, resume, sign, review, rows, marks, release, gate-rows, gate-log, until, quick and its five parts, health-program, linux, canary-step, release-channel-e2e, event-ledger, no-silent-stops, graph-crash-recovery, hotreload, speed-board) | - |
| `scripts/release*`, `scripts/lib/release*` | release-channel-e2e, release-sign, land-release, update-release-updater | - |
| `scripts/fast.sh`, `scripts/lib/fast-rows.sh`, `scripts/lib/fast-row-exec.sh`, `scripts/fast-path.exclude` | fast-row-environment, land-rows, land-gate-rows, release-sign | `mirror:scripts/lib/fast-rows.sh` |
| `rust/*` except `rust/wa-term/*` | **the whole suite** (`*`) | - |

Why `rust/*` is the whole suite: every row this runner starts *is* the built binary (`WA_SCRIPT=<row> wa`), and
the pty rows drive it, so no list of rows can be proved to cover a change in an arbitrary crate. `rust/wa-term/*`
is the one crate whose drawing rules the transcript rows judge directly, and it keeps its derived list.

**Derivation, not resemblance.** Each rule's rows must reach its area by a measured path: the row's own text
names the area, or names one module that names it, or reaches the rule's link file. That is proved on every run by
`scripts/test-required-rows.sh` section 3, against the tree (a row that cannot be reached, a row this fast path
does not run, a pattern that matches no tracked file or an exception that matches nothing all fail it). Two rules
also carry a `mirror:` link, and the test proves the *reachability* while the `why` states the mirror judgement:
`lua/core/cli_view.lua` draws the same transcript rules the Rust renderer ships.

## 3. Item 2 - the command, and the runner

`scripts/required-rows.sh` (3246688a, 97 lines):

- `scripts/required-rows.sh` - the branch's changed paths against the merge base with `main`,
  **committed and uncommitted and untracked** (`git diff --name-only <base>` + `git ls-files --others`), because a
  worker narrows a run before the last commit as often as after it;
- `scripts/required-rows.sh <base>` - the same against a named base;
- `scripts/required-rows.sh --paths <path>...` - exactly those paths.

STDOUT is one row path per line (comments start with `#`), plus the single line `*` when the whole suite is
required. EXIT: 0 rows printed, 3 the whole suite is required, 4 the base could not be resolved (nothing read, so
nothing proved), 2 usage. A base that cannot be resolved is never guessed.

`scripts/fast.sh` (3246688a) now treats `WA_FAST_ROWS` as a **floor**: before it filters, it asks
`scripts/required-rows.sh` for the branch's own diff and

- **adds** every required row the request omitted and **names it with its reason** ("`<row>` was not in `<request>`;
  this branch's change requires it (`<why>`) - it runs");
- runs the **whole suite** and says which path did it, when any changed path has no row list (exit 3);
- runs the whole suite and says why when the diff cannot be read (exit 4) - an unreadable diff never narrows;
- reports, by name, a required row this fast path cannot run (a row in `scripts/fast-path.exclude`, or one a copy
  of the map names and this tree does not have) instead of adding a row the filter would refuse.
The checks below it, the core rows and the refusal rules are untouched.

## 4. Item 3 - the tests

`scripts/test-required-rows.sh` (new, 272 lines, 3246688a + 338a8101 + 76eea149 + e280ea68), wired as
`check required-rows bash scripts/test-required-rows.sh` in `scripts/fast.sh` (3246688a) - so it runs in **every**
fast run, narrowed or whole, and no land plan has to ask for it. 22 checks, ~6 s, no node, no cargo:

1. the map names the three transcript rows for **both** transcript files (`lua/core/cli_view.lua` and
   `rust/wa-term/src/transcript.rs`); `turn-signal` and `remote-pending` for `lua/core/tools.lua`; `land-until`
   and `feature-health` for `config/features/features.json`;
2. the plan’s name rule, kept - `lua/core/canaries/whatsapp-index.lua` requires
   `scripts/test-whatsapp-index.lua` - the check that caught a version of this branch that narrowed LESS than the
   plan it replaced;
3. the stated defaults: a source path nothing accounts for is `full` **and exit 3**; a document is `none`; an
   unrunnable test file (a `.mjs`/`.sh` row, a row the ledger excludes, a deleted row) is a `skip` with its
   reason; a changed row requires itself;
4. the derivation of every rule, against the tree (above) - this is the check that keeps the table honest;
5. `wa_fast_row_merge`: a required row the request omitted is added *and named with its reason*; a `full` report
   stops the merge (exit 3); a `skip` is reported and never added;
6. the command: `--paths` output and exit codes, an unknown base (exit 4), and the **diff mode on a real git
   repository** - a document-only change prints "no row is required" and exits 0, an **untracked** unaccounted
   file turns it into `*`/exit 3 and is named, and a repository with no resolvable base exits 4.

It refuses to run on the operator's home (`scripts/lib/scratch-home.sh`, guard called while `HOME` is still the
operator's, scratch root from `wa_scratch_root` because this node's `TMPDIR` is inside the real store), and every
fixture it writes lives under that scratch root.

## 5. Item 4 - how big a narrowed run is now

The ten landings below are `main`'s own first-parent history at 51b63d9a, each measured on **its own diff**
(`git diff --name-only <landing>^1 <landing>`). *Before* is the planner's rule as it stands today - the real
`lua/core/land.lua` `M.gate_rows`, run under the node's host (scratch home, `WA_SCRIPT`) against this tree's row
inventory (361 candidate rows); *after* is `scripts/required-rows.sh` on the same paths. Minutes are the recorded
per-row milliseconds (`git wa-fast-timings.tsv`, every one of the 361 rows has a record) over the set **plus the 29
never-dropped core rows**, which every narrowed run pays; the whole suite is 361 + 29 rows = **25.7 min**.

| landing | paths | rows before | rows after | min before | min after |
|---|---|---|---|---|---|
| 51b63d9a regenerate | 1 | 2 | 2 | 3.2 | 3.2 |
| 69b1f75e tool-args (dispatch) | 5 | 128 | 128 | 13.4 | 13.4 |
| 8421e84a pinned-prompt | 4 | 0 | 0 | 3.2 | 3.2 |
| 7e38abe9 features-never-break-silently | 3 | 24 | 25 | 3.7 | 3.8 |
| 0238b6dd pinned-prompt (pty) | 13 | 23 | **whole suite** | 4.6 | **25.7** |
| a7c5d503 tool-args (rows) | 4 | 3 | 4 | 3.5 | 3.6 |
| 8010d293 regenerate | 1 | 2 | 2 | 3.2 | 3.2 |
| 23df63ba tool-args (arguments) | 4 | 128 | 128 | 13.4 | 13.4 |
| 1cc642f8 whatsapp-hold | 30 | 1 | **whole suite** | 3.3 | **25.7** |
| 4f90e15a speed-board | 10 | 3 | 28 | 3.5 | 5.3 |

No landing requires FEWER rows than before (asserted landing by landing while measuring; the first pass found that
I had dropped the plan's `test-<module>` name rule, and e280ea68 restored it).
Seven of ten move by 0-1 rows; two go to the whole suite because they touched a Rust crate (1cc642f8:
`rust/components/wa-whatsapp/*` and `rust/wa-capabilities/*`; 0238b6dd: `rust/wa-term/*` plus
`rust/wa-capabilities/src/host.rs`); one (4f90e15a) goes from 3 to 28 because the naming scan now also applies to
`scripts/*` paths - 24 rows name `scripts/fast.sh` - where the old planner pulled nothing for them.

**The three landings of the incident**, full diffs:

| landing | rows before | rows after |
|---|---|---|
| b79da519 chat-view-round-2 | 167 | **whole suite** |
| dc2a60ce features-never-break-silently | 30 | **whole suite** |
| 793d910f tool-args-honest-and-same-on-peers | 157 | **whole suite** |

All three touched a Rust crate (`rust/wa-term`, `rust/wa-sentinel`, `rust/wa-capabilities`), so the map's answer is
the whole suite: 16.2, 4.4 and 14.6 minutes become 25.7. On their `lua/` + `scripts/lib/` paths alone - the part
the map is able to narrow - the answer is:

| landing | rows before | rows after | what the map ADDS |
|---|---|---|---|
| b79da519 | 167 | 168 | **`scripts/test-cli-flow.lua`**, the row that was red |
| dc2a60ce | 30 | 33 | features-defaults, features-gate, no-silent-stops |
| 793d910f | 157 | 163 | fast-row-environment, land-gate-rows, land-release, land-rows, release-sign, wit-deps |

b79da519 is the mission in one line: 167 rows chosen by the planner, the one that draws the transcript was not
among them, and the map adds exactly it.

## 6. What this does NOT cover, and what a reader should not infer

- The pty rows (`scripts/test-*-pty.mjs`) are **not** rows this fast path runs. A change to one is a `skip` with
  its reason (the nightly gate runs it); the map cannot conjure a Lua row that covers it.
- A Rust crate other than `rust/wa-term` is the whole suite. That is deliberate: the binary is in every row.
- The map is 14 areas. Everything else is reached by the naming rule, and a path nothing names is the whole
  suite, said by name. The map can be extended the same way - add a rule, and `scripts/test-required-rows.sh`
  judges the derivation.
- The *before* column is the **planner's** rule, not what each worker actually typed into `WA_FAST_ROWS` during
the G wave; those hand-typed lists are not recorded anywhere recoverable. The runner-side change (item 2) is what
makes a hand-typed list unable to leave a required row out.
- Nothing here was run as a release, and no fleet node was touched.

## 6b. Self-review (self-review, not an independent review)

What I re-read before committing, and what it changed:

- the ten-landing measurement caught a REGRESSION in my own first version: I had kept the naming rule and the
  changed-row rule but dropped the plan’s `test-<module>` name rule, so the branch required FEWER rows than the
  plan it replaced for `lua/core/canaries/whatsapp-index.lua` (three whatsapp rows) and
  `lua/core/telemetry.lua` (one). e280ea68 restored it and two checks in the row now fail without it. Measuring
  before/after per landing is what found it; a claim of "never fewer" without the sweep would have been false.
- reading the new code again found a way to HANG: with an empty candidate list `grep -lF` reads STDIN, so a tree
  with no rows would have waited for input that never comes. c3972b94 adds `< /dev/null` and I checked it with a
  stdin that yields nothing (`sleep 25 | timeout 10 ...`): exit 3 in under a second, not 124.
- rule (16): `scripts/test-required-rows.sh` fails on the base - run against a `--detach` worktree of 51b63d9a
  with only the test copied in, it stops at `wa_fast_required_rows: command not found` (exit 1). The worktree was
  removed afterwards.
- the report cites a commit per claim; the numbers in section 5 were re-measured after e280ea68.

What I could NOT verify:

- the ten landings’ *before* column is the planner’s rule run today, not the hand-typed `WA_FAST_ROWS` each
  worker actually used during the G wave (not recorded anywhere recoverable);
- the `mirror:` link for `rust/wa-term/*` is a judgement (the Lua renderer implements the same drawing rules);
  the test proves the rows reach `lua/core/cli_view.lua`, not that the two implementations agree;
- the estimated minutes are the recorded per-row milliseconds from `git wa-fast-timings.tsv`, not a fresh
  wall-clock measurement of each set.

## 6c. The narrowed run this branch requires (what it did, and what it did not prove)

`flock -o ~/Work/missions/.suite.lock env WA_FAST_ROWS=/tmp/rtr/wa_fast_rows.txt bash scripts/fast.sh`, with the
request generated by `scripts/required-rows.sh` for this branch's own diff (5 paths: `scripts/fast.sh`,
`scripts/lib/fast-rows.sh`, `scripts/required-rows.sh`, `scripts/test-required-rows.sh`, the report):

- `fast: narrowed by the landing plan (.../lua.request): 49 of 361 Lua rows; the never-dropped core rows are
  included, and every contract check below still runs` - the 25 required rows plus the 29 core rows, 5 of them
  counted once;
- 148 checks in 821 s and **6 failures, none of them this branch's** (each one measured on a `--detach` worktree
  of the base 51b63d9a, same binary, same row): `scripts/test-edit-aliases.lua` (fails identically on the base at
  its line 37), `scripts/test-graph-quarantine-evidence.lua` (`graph_component_unavailable` on the base too, and
  it hit the 120 s watchdog in the run), and the three pty checks `esc-stops-pty`, `tui-chrome-pty`,
  `run-block-pty` (17 ok/1 failed, 17 ok/1 failed, 11 ok/1 failed - the same counts on the base).
  `install-guards` passed alone on both trees (exit 0, 0 failures) and failed 6 checks only inside the run: it
  overlapped an install that a landing was pushing to this node at that minute.
- the new row itself ran inside that run, narrowed and all: `fast: required-rows ok (22895ms)` - the check
  line added in 3246688a is not narrowable, which is how a land plan can never ask for it or leave it out;
- the merge had nothing to ADD here, because the request came from the same command: the "says so by name" path is
  proved by `scripts/test-required-rows.sh` section 5 (`added<TAB><row><TAB><why>`), not by this run.

## 7. Texts to approve (verbatim)

Operator- and worker-facing strings this branch adds:

1. `fast: NOT NARROWED - the whole suite runs: a changed path has no row list that covers it`
2. `fast:   <path>: <why>` (one line per path, under the line above)
3. `fast: NOT NARROWED - the whole suite runs: the branch's changed paths could not be read (<why>)`
4. `fast: <row> was not in <request>; this branch's change requires it (<why>) - it runs`
5. `fast: required row <row> cannot run in this fast path: <why>`
6. `fast: narrowed by the landing plan (<request>): <n> of <m> Lua rows; the never-dropped core rows are included, and every contract check below still runs`
7. `# required rows for <n> changed path(s) since <base> (<sha>)` / `# required rows for <n> named path(s)`
8. `# no row is required by these paths`
9. `# WHOLE SUITE: <path>: <why>`
10. `# not a row this path can give: <row> (<why>)` / `# <path>: <why>` / `# <path>: no row names this document and no rule covers it: what it needs are checks (docs/HOST.md -> prompt-docs), not rows`
11. `required-rows:no_base: no main and no origin/main in <tree>, so the branch's changed paths cannot be read (WA_FAST_BASE names a base)`
12. `required-rows:unknown_base: <base> is not a commit in <tree>`
13. exit codes of `scripts/required-rows.sh`: `0` rows, `3` the whole suite is required, `4` the base could not be
    resolved, `2` usage.

## 8. Proposed factory text (FACTORY.md / HANDOVER.md) - proposed, never written

For FACTORY.md, under the wave/suite rule:

> A worker's narrowed run is not hand-written. `WA_FAST_ROWS` is a FLOOR: `scripts/fast.sh` adds every row the
> branch's own diff requires (`scripts/required-rows.sh`, the map in `scripts/lib/fast-rows.sh`) and names each
> one it adds. A changed path that no rule accounts for makes the run the WHOLE SUITE and says which path did it;
> an unreadable diff never narrows. So the wave rule reads: run
> `flock -o ~/Work/missions/.suite.lock env WA_FAST_ROWS=<file> bash scripts/fast.sh` with the rows you believe
> your change touches, and read the `fast:` lines: they are the run telling you what it added.

For HANDOVER.md, in the list of things that go red on main after a landing:

> When a row goes red on main after a landing, the first question is not "who broke it" but "did the round's run
> include the row that draws that code". The map in `scripts/lib/fast-rows.sh` is where that question is answered
> (`scripts/required-rows.sh --paths <changed paths>`); a rule missing there is a line to add, and
> `scripts/test-required-rows.sh` proves the rule is derived from what the row actually loads.

Proposed change to the factory's mission briefing template (`~/Work/missions/*.sh`, outside this tree, for the
orchestrator to apply):

```diff
- Run ONLY: the rows for the files you touched (narrowed: `flock -o ~/Work/missions/.suite.lock env
- WA_FAST_ROWS="<row paths>" bash scripts/fast.sh`, see scripts/lib/fast-rows.sh)
+ Run ONLY: the rows for the files you touched (narrowed: `flock -o ~/Work/missions/.suite.lock env
+ WA_FAST_ROWS="<row paths>" bash scripts/fast.sh`, see scripts/lib/fast-rows.sh). `bash
+ scripts/required-rows.sh` prints the rows your branch's diff requires; the runner adds any you left out and
+ names them, and it runs the whole suite when a changed path has no rule.
```

## 9. Commits

- 3246688a - the map, `wa_fast_required_rows` / `wa_fast_row_map_rules` / `wa_fast_row_merge`, `scripts/required-rows.sh`, the `scripts/fast.sh` narrowing block, `scripts/test-required-rows.sh` and its `check required-rows` line.
- 338a8101 - `lua/core/canaries/*` in the features rule; a test file this run cannot run is a `skip`, not the whole suite.
- e280ea68 - the plan's `test-<module>` name rule restored (a row whose file name carries `test-<module>`
  belongs to that module), found by measuring the ten landings, plus the two checks that keep it.
- 76eea149 - a test file's coverage is itself (another test that mentions it cannot vouch for it); a `scripts/fast.sh` check that names a path accounts for it.
