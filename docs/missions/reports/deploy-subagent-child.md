# deploy-subagent-child - a child that pauses, is named, and comes back

Branch `change/deploy-subagent-child`, base `e832e152` (item: the named limit of
`docs/missions/reports/deploy-never-starved.md`, "What this does not claim": *a subagent child that is already
running keeps running*).

| item | commit |
| --- | --- |
| 1. the held line names the request's OWN bound, and says whose the 1800 is | `6adaa0a5` |
| 2. `/health` names every running subagent child, so the sentinel can name and judge it | `496c0985` |
| 3. a child pauses at its own step boundary and the runtime gives the same run back | `f343a648` |
| 4. the cross-process proof (a real node, a REAL child, the real sentinel, the node's own tick) | `83191140` |
| docs, the row wired into `scripts/fast.sh:989` and `scripts/test.sh:1377` | `d005d2d6` |

Citations are `git log -S` / `git show`. Every claim below names the commit that implements it and the command
that produced the number; nothing here is claimed that a run did not show.

## 1. The premises, re-measured (this laptop, 24/11 02:39Z and after)

**"a child in flight still holds the node until it ends; the sentinel names it (`N subagent(s) running, M queued`,
no session) and refuses to pass the bound over it"** - **true, and worse than the report said: the hold has NO
bound at all.** Measured with the real sentinel binary of this tree against a stub `/health` on loopback and a
scratch home (`WASM_AGENT_HOME`), a deploy request 30 s old:

```
busy:      1 holder(s) of the node
  busy     (no session named)  1 subagent(s) running, 0 queued for an unrecorded time
```

and past its bound the request neither proceeded nor failed - it kept WAITING, for ever, because a holder that
names no session is never passed over (`holders::bound_verdict`'s `Verdict::Wait`) and never failed:

```
deploy held: the node is busy: ...; the holder `1 subagent(s) running, 0 queued` names no session, so nothing
proves it paused ... - retried next tick        (WA_DEPLOY_HOLD_BOUND=1, installer did NOT run)
```

**"the held line said `bound 1800s` while the report says 180 s"** - **both numbers are real, and they answer
different questions; the held line quoted the wrong one for the request.** Where each comes from:

| number | code | variable | what it governs |
| --- | --- | --- | --- |
| **180 s** | `hold_bound_secs()`, `rust/wa-sentinel/src/main.rs:2515` | `WA_DEPLOY_HOLD_BOUND` | when THIS request may pass over holders that have PAUSED |
| **1800 s** | `deploy_idle_bound_secs()`, `rust/wa-sentinel/src/main.rs:2501` (and `scripts/upgrade.sh:656` `DEPLOY_IDLE_BOUND`) | `WA_DEPLOY_IDLE_BOUND` | the INSTALLER's own wait for an idle node once it runs |

The held line was built by `announce_hold` from `deploy_idle_bound_secs()` - the installer's number - while
`status` printed `past 180s the sentinel proceeds if every holder has paused`. An operator reading the hold was
told a bound ten times the one the request actually has. Fixed: `hold_line()` (`6adaa0a5`) names the request's own
bound and says the second number is the installer's; `WA_DEPLOY_HOLD_BOUND=0` is now said in words instead of
"after its 0s bound".

**"the first live run 22/11 14:39Z: `(no session named) 3 turn(s) admitted and not started for an unrecorded
time`"** - **not re-measured here** (the retained sentinel log of that day is not part of this branch, and the
brief's line is about the queue, not the child: `queue_sessions` names admitted turns since 23/11, `496c0985`'s
neighbour `a_queued_turn_is_named...`). Not claimed.

**"a swap over a running child loses its work"** - **true in the base code**: `Manager::recover()` reads any
unsettled record from another boot as `unknown` ("not attached to this runtime, so it may have died and must not
be silently replayed"), and `unknown` is never replayed. The test that pins it is
`subagents::tests::a_record_left_running_by_another_boot_reads_unknown` (unchanged, still green).

## 2. What was built

**2a. The child is NAMED (`496c0985`).** `subagents::summary()` (what `/health` publishes as
`subagents_detail`) now lists every live task once: `subagent_id`, `session_id`, `parent_session_id`, `profile`,
`state`, `started_at`, `created_at` - no prompt, no transcript, no credential. `/health`'s strict `subagents`
counts gain `paused`. `rust/wa-sentinel/src/holders.rs` turns each named child into a holder
(`label = "subagent <profile>"`), keeps the node's COUNT as the authority on how many there are (a node that
names fewer than it counts still leaves an unnamed holder that is never passed over, and never failed), and
prints it:

```
busy     session c41d0000  subagent explore 5s  working              <- a running child, named
busy     session c41d0000  subagent explore 30s  paused for the deploy <- the runtime says it paused
```

**2b. The child PAUSES (`f343a648`).** `deploy_pause.at_boundary` no longer returns `nil` for a subagent: it
calls `child_boundary`, which pauses it on BOTH signals (a waiting request as well as the installer's marker -
work has no reader to finish a step for), records the pause under the CHILD's session, writes the checkpoint into
the child's own notes, and schedules **no turn wake**: the promise is kept by the RUNTIME that started it, not by
a session a reader has to resume. The run ends with state `paused` and the continuation prompt its own pause
wrote (`child_resume_prompt`).

**2c. The runtime KEEPS the promise (`f343a648`).** `pause_view` records the pause on the durable task record:
`state = "paused"`, `settled = false` (so the completion the parent is owed is still owed), the `resume` blob,
`paused_at` and `pause_note`. `await` answers at once with `paused` instead of holding the parent's step for the
bound. `recover()` keeps a DELIBERATE pause (`state: "paused"` with a non-empty `resume.prompt`) instead of
reading it as `unknown`, and starts its cancel flag `false` so it is runnable. `resume_child` re-dispatches the
SAME task with the continuation prompt, refused by name for a task that is settled, foreign, unknown, or still
running. `lua/core/completions.lua`'s tick gives a paused child back once nothing waits for a deploy (`give_back`),
and names a refusal on the row instead of retrying silently for ever.

That is the whole loop, and it is what "no lost child result" means here: the same task id, the same session, the
same receipt, and the completion the parent was always owed.

## 3. The proof, and what fails on the base

`scripts/test-deploy-child.sh` (wired into `scripts/fast.sh:989` and `scripts/test.sh:1377`) drives the real thing
across processes in one scratch home and one scratch ledger: a real `wa serve` node, a stub model on loopback, a
REAL subagent on the runtime's own thread and interpreter, the REAL `wa-sentinel` binary built from this tree,
a fake installer, and the node's own placement tick.

| what it asserts | on this branch | on the base (`e832e152`, separate worktree, tests copied in) |
| --- | --- | --- |
| `/health` names the running child's session | `ok: /health names the running child's session (3b75285c)` | **FAIL `/health named no running child`** (the base publishes counts only) |
| `wa-sentinel status` names it | `ok: status names the child's session and its profile` | **FAIL** (`expected 'session   subagent explore'`, got `(no session named)`) |
| the child pauses at its step boundary | `ok: the runtime reports the child as PAUSED (7s after the turn began)` | **FAIL `the child never paused`** |
| with it paused the node is IDLE, so no bound is needed | `ok` | **FAIL** (never paused) |
| the pause is recorded under the child's session | `ok` | **FAIL** |
| the installer runs | `ok: the installer ran with the child paused` | ok on the base too (the child merely finished - see below) |
| the record the swap sees | `paused settled=false` + the continuation | **FAIL** (`completed settled=true`, no continuation) |
| the same run continues and settles completed | `ok` | ok on the base too (it never stopped - see below) |
| the resumed run was ASKED to continue | `ok: ... asked to continue, not to start the task again` | **FAIL** (every child call carries the original task) |
| the parent is told the child settled | `ok: child_completions: delivered` | ok on the base too (a completed child is delivered) |

`deploy child: 9 failure(s)` on the base, `deploy child ok` (20 checks) on this branch.

**Two of those rows passed on the base for the wrong reason, and were fixed rather than counted**: (1) "the node
went idle" is true of a base tree too, because a child that FINISHES also idles the node - so the row now waits
for `subagents.paused >= 1` first and only then claims the idle; (2) "the same run continued" was inferred from
"it settled completed", which a child that never stopped also satisfies - so the stub now records what each child
call was ASKED, and the row requires a later child call carrying `[deploy pending] This child run paused`. Both
changes are in `83191140`'s final form and are why the base reports 9 failures where the first draft reported 8.

**Unit rows.** `scripts/test-deploy-pause.lua`: the old assertion *"a subagent never pauses: its parent owns the
continuation"* is replaced by 12 rows of the new rule (a child pauses, schedules NO turn wake, keeps its
task in the continuation, pauses once, pauses for a merely WAITING request too, and keeps working when nothing
waits) - `deploy claim wait ok (114 checks)`. On the base the same file fails at its first new row:
`lua error: [1:18]: a running child pauses when a deploy is waiting`. Rust: 19 `holders` tests (4 new), 30
`subagents` unit tests (2 new: `a_paused_child_is_held_unsettled_and_given_back_by_resume`,
`a_pause_survives_the_boot_that_replaced_the_node`), 161 sentinel tests, `queue_tests`' hold-line row rewritten to
assert the request's own 180 s AND that the 1800 is spelled as the installer's.

## 4. Texts to approve (verbatim)

1. The held line (`rust/wa-sentinel/src/main.rs`, `hold_line`):
   `{why} (waiting for idle: a running turn pauses at its next step, so the node can go idle; this request may proceed over the holders that PAUSED after its {hold}s bound; the installer's own wait for idle is a different bound, {idle}s)`
   and, with `WA_DEPLOY_HOLD_BOUND=0`: `... this request has no bound of its own (WA_DEPLOY_HOLD_BOUND=0), so it waits for every holder to pause; ...`
2. The child's own pause sentence (`deploy_pause.say_child_pause`):
   `deploy pending: the node is installing a new build (<to>); this child run paused at its own step boundary, so the node can go idle and the install can start; nothing is lost - the runtime that started it gives the same run back after the swap, from its own session, and its result still reaches the parent that asked for it`
   (and the same sentence opening `deploy waiting: ` + `waiting for the install of <sha> ...` for a merely waiting request).
3. The continuation the resumed run is asked (`deploy_pause.child_resume_prompt`):
   `[deploy pending] This child run paused at its step boundary because the node was waiting for, or installing, a new build (<to>), and the node is back. This is the SAME child run, continued - not a new task and not a fresh start: this session holds everything it had already done.`
   `Re-establish the real state from the machine first (files, `git status`, processes), then continue the task below and say plainly what had already been done before the pause.`
   then the task.
4. What the parent's `await` answers for a paused child (`subagents.rs`, `await_task`):
   `This child paused at its own step boundary because the node is waiting for, or installing, a build. The node gives the same run back after the swap, from the child's own session, and its completion still arrives. This is not a failure and never permission to start it again.`
5. What `resume` answers (`subagents.rs`, `resume_child`):
   `The paused run was given back to the runtime and continues its own task from its own session.`
6. The completion-outbox detail (`lua/core/completions.lua`, `give_back`):
   `paused for a node install; given back to the runtime, which continues the same run from its own session`
   and, on a refusal: `paused for a node install; the runtime did not give it back: <the refusal>`.
7. New refusal names: `subagent_not_resumable: this run has already settled`, `subagent_not_paused: this run is <state>`, `subagent_paused_without_a_continuation` (settled as a failure rather than left resumable for ever).
8. `wa-sentinel status` holder lines for a child: label `subagent <profile>`; state `paused for the deploy` when the runtime says `paused`.

## 5. How this was checked, and with which stores

* Every test here creates its own scratch `WASM_AGENT_HOME` under `$TMPDIR` and refuses nothing less: the row
  exports it before the node boots, and the Rust unit tests use `temp_root(...)` (a new directory per test). The
  operator's own `~/.wasm-agent` is never read or written.
* The stores the row reads are the node's OWN, created by the product: the node's `serve.db` (its ledger), the
  node's `/health`, the runtime's durable `subagents/<id>/record.json`, and the sentinel's box under
  `$WASM_AGENT_HOME/.wasm-agent`. `scripts/lib/deploy-child-e2e.lua` opens the ledger with `memory.setup()` (the
  product's own setup) and only reads; the child session is found by the `objective='subagent'` mark that
  `lua/core/subagents.lua` writes, not by a title this test invented.
* No live fleet was called: no `wa call`, no `tools.remote`, no `wa land`, no deploy to any peer; the only
  network is a stub model on `127.0.0.1` and the node's own port.
* The narrowed fast path was STARTED exactly as the brief says
  (`flock -o ~/Work/missions/.suite.lock env WA_FAST_ROWS=/tmp/rows-deploy-subagent-child.txt ... bash scripts/fast.sh`)
  and waited **17 minutes without running a row**: `main-health` held `~/Work/missions/.suite.lock` with its own
  full run and two other missions were queued behind this one, so the queued `flock` was cancelled for the same
  reason the earlier mission's report gives - it was blocking the runs behind it. The rows were then run ONE AT A
  TIME instead (rule 15: a single test file does not need the suite lock), each in its own scratch home and
  ledger, with the gateway variables cleared:

  | row | result |
  | --- | --- |
  | `scripts/test-deploy-pause.lua` | `deploy claim wait ok (114 checks)` |
  | `scripts/test-deploy-wait.lua` | `deploy wait ok (59 checks)` |
  | `scripts/test-completion-deploy-wait.lua` | `completion deploy wait ok (16 checks)` |
  | `scripts/test-completion-outbox.lua` | `completion outbox ok` |
  | `scripts/test-completion-packet.lua` | `completion packet ok (193 checks)` |
  | `scripts/test-subagent-message-contract.lua` | `subagent message contract ok (61 checks)` |
  | `scripts/test-deploy-child.sh` | `deploy child ok` (20 checks) |
  | `scripts/test-deploy-wait.sh` | `deploy wait ok` |
  | `scripts/test-deploy-bound.sh` | `deploy bound ok` |
  | `scripts/test-deploy-resume.lua` | **FAIL** `:95 an unrelated wake does not fire when the deploy ends: expected 0, got 1` - **the same failure on the base worktree, same command, same scratch home**: pre-existing, not this diff |
  | `scripts/test-subagents-profiles.lua` | **FAIL** `policy_fixture_requires_isolated_wrapper` - **the same on the base**: the row demands the fast path's isolated wrapper, which a direct run does not provide |
  | `scripts/test-subagents-integration.lua` | **FAIL** `coding-child source repository required` - **the same on the base**: the row needs `FAST_*` variables a direct run does not set |
  | `scripts/test-subagent-selection.lua` | **FAIL** `no such table: orchestration_policy` - **the same on the base**: the row expects a ledger the node's own setup prepared, not a bare `--db` file |

  Rust: `cargo test -p wa-capabilities --lib subagents::` 30 passed; `cargo test --manifest-path rust/wa-sentinel/Cargo.toml`
  161 passed (19 of them `holders`).

## 6. What this does not claim

- **A child inside a long call still holds the node.** The pause is a STEP boundary: a child in a `bash` call or
  a slow model call pauses when that call returns, exactly as a turn does. Past the bound the sentinel then names
  it (`session <8>  subagent explore 3m  working`) and FAILS the request by name - which is the same answer a
  working turn gets, and the report of `deploy-never-starved`'s SHOULD section applies unchanged.
- **A child whose parent session never watched it is resumed late.** The node gives a paused child back from its
  completion-outbox row (`lua/core/completions.lua`), which exists for every child admitted by a local turn.
  `completions.watch` deliberately skips a RELAYED run (`ctx.remote`: the peer owns the continuation), so a child
  admitted by a peer's relayed turn has no row here and stays `paused` until its record is swept. Not measured on
  a two-node fleet (out of scope: nothing on a live peer), and named here rather than papered over.
- **Not verified on a live deploy.** The swap is simulated: the request is cleared (or the installer fake runs) and
  the node's own tick resumes the child in the SAME process. `recover()`'s handling of a pause across a real
  restart is covered by a unit test (`a_pause_survives_the_boot_that_replaced_the_node`) and not by a restart of
  this node.
- **The 22/11 14:39Z line** in the brief could not be re-measured (section 1).
- **`WA_DEPLOY_IDLE_BOUND` and `WA_DEPLOY_HOLD_BOUND` remain two knobs.** The line now says which is which; it does
  not merge them, because they govern different waits (a request's hold, the installer's idle gate).

## 7. Knobs

| variable | default | what it does |
| --- | --- | --- |
| `WA_DEPLOY_HOLD_BOUND` | `180` | now NAMED in the held line; seconds a held request waits before it may pass over holders that PAUSED |
| `WA_DEPLOY_IDLE_BOUND` | `1800` | the installer's own wait for an idle node, now named as the installer's |
| `WASM_AGENT_SUBAGENT_ROOT` | `<home>/.wasm-agent/subagents` | where a child's durable record lives (unchanged); a paused child's `resume` blob is in it |
