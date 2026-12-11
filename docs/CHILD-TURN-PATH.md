# The path a child's work takes (subagent redesign, step 5)

Written first, before the change, so the slice has a measured baseline and an honest list of what is left.
Branch: `change/wa-session-childsubagent-redesign-p5-turns` (base origin/main `ea58edbc6`).
Measured 2026-12-11 by reading `lua/core/subagents.lua`, `lua/core/child_state.lua`,
`lua/core/agent.lua`, `lua/core/completions.lua` and `rust/wa-capabilities/src/subagents.rs`, and by
running ONE real child end to end (probe `wa_subagent_run` through `host.subagent('start')`, profile
`explore`, prompt "say hi from the probe", settled `completed` in 4.7 s).

## What the probe measured (before this slice)

    t=0.0s  row: kind=child state=running host_pid=3992552 host_boot=3992552-... lease_until=now+120
                 run_started_at=now                     <-- written by session_row.rs `running`
    t=4.7s  row: state=completed settled_at=now error='' <-- written by session_row.rs `settled`
    result  delivered_via='result' (claimed by child_state.claim_delivery from the `result` verb)
    record.json keys: accounting, boot, created_at, depth, id, idempotency_key, node_id, owner_user,
      parent_run_id, parent_session_id, pid, profile, result, session_id, settled, settled_at, spec,
      started_at, state, timeout_seconds
    record.json spec keys: allowed_tools, context, depth, event_node_id, id, idempotency_key, instructions,
      limits, locks, model, node_id, owner_user, parent_run_id, parent_session_id, profile, prompt,
      provider, raw_decided, raw_mode, resources, role, run_origin, session_id, timeout_seconds, title

So the child's LOOP is already the ordinary one (`agent.new(session_id, emit, role, user, node)` +
`run(prompt)`, the same `lua/core/agent.lua` a main session runs). What was not ordinary is where the
turn's INPUT and its SETTLEMENT come from: a private `record.json` the Rust Manager wrote, and a write the
Rust Manager made after the runner returned.

## The five responsibilities: before this slice, and after it

| # | responsibility | before | after this slice |
|---|---|---|---|
| 1 | who creates the child's session row | `M.start` (lua/core/subagents.lua) writes the session with `memory.start_session`; the Rust Manager's `rows.admitted` then marks it `kind='child'`, `child_id`, `state='queued'`, lease, `host_pid`/`host_boot` | unchanged, **plus** `M.start` writes the turn's durable input (`child_spec`: prompt, locks, profile, allowed_tools, instructions, limits, model, provider, depth) onto the same row before the runtime is asked to admit it |
| 2 | who dispatches the turn | the Rust Manager: `Manager::start` -> own thread (`run_child`) -> `runner(receipt)` -> `set_factory`'s fresh interpreter -> `wa_subagent_run(receipt)` | **still the Rust Manager** (see "what is left"); what changed is that the turn it dispatches now takes its input from the row, so a dispatcher that only knows the child id can run the same turn |
| 3 | who renews the lease at step boundaries | the child's OWN turn: `lua/core/agent.lua` calls `child_state.renew(session_id)` at each round boundary; the Rust Manager also leases it at `running` | unchanged (this was already out of the Manager) |
| 4 | who writes result / settled_at | the Rust Manager: `settle_view` -> `rows.settled` (CAS: `state NOT IN ('completed','failed','cancelled','lost')`) from the JSON the runner returned; `record.json` too | **the child's turn itself**: `wa_subagent_run` claims the row (`child_state.claim`: `running` + lease + this process's pid/boot) and settles it (`child_state.settle`, the same CAS the runtime uses). The runtime's own write is then a no-op on a settled row, so the two cannot disagree |
| 5 | who delivers the completion | `lua/core/completions.lua` outbox + `child_state.claim_delivery` (one compare-and-set on `delivered_at`), reading the row | unchanged (already row-based since phase 1) |

## What this slice did NOT move (step 5's second slice, step 8's deletion list)

Still owned by `rust/wa-capabilities/src/subagents.rs` after this slice:

1. **The dispatch itself.** `Manager::start` builds a `Task`, inserts it in the in-memory `HashMap`, and
   spawns the OS thread that calls the runner. Nothing in Lua claims a `queued` child row to run it: the
   claim `child_state.claim` makes is the turn's, after the Manager already decided to run it.
2. **Capacity, queue depth and cancellation.** `acquire`/`release` (bounded concurrency), `queue_full`,
   `node_full`, `cancel` (the `AtomicBool` + socket shutdown) and the deadline (`TaskContext`).
   `host.subagent('start'|'cancel'|'alive'|'capacity')` is the only way to reach them.
3. **`record.json`** (`~/.wasm-agent/subagents/<id>/record.json`): still written at admission and at
   settlement, and it still carries the ONLY copy of `spec.resume` (the continuation prompt of a child that
   paused for a node install), `accounting` (what served the run and what it cost) and `event_node_id`.
   `child_state.view` reads `accounting`/`model` from it.
4. **`idem`** (the in-memory idempotency map) and `recovery_error`.
5. **The pause path** (`pause_view`: state `paused`, the resume prompt, `paused_at`/`pause_note`) is
   still written by the Manager; a paused child's row stays `running` until the Manager writes `paused`.
6. **The event journal** `journal::create` (`events.sqlite` per child).

7. **A reader can see the settlement a beat before the accounting.** The turn writes the row's state/result
   first; the runtime writes `record.json` (which carries `accounting`) after its runner returns. Between the
   two, `child_state.view` answers `accounting.usage.reason = no_child_report` for a child that has just
   settled. Measured window: milliseconds; the previous order had the same window in the other direction.

So: the row is now the child's INPUT and its SETTLEMENT, the runtime is the thing that gives it a thread.
Making the dispatch row-driven (a session dispatcher that claims `queued` child rows) is what retires 1-2;
deleting `record.json` needs 3 moved onto the row first (`resume`, `accounting`), and the pause path (5).

## Measured after the change: two real children through the runtime, with this tree's Lua

Both were started by `M.start` on a scratch node, with the provider pointed at a dead port so no session paid
for an answer.

    a child whose budget lock was 5 s              row t=0.0 state=running, host_pid=<pid>
                                                   row t=5.2 state=failed settled_at set, error
                                                     "subagent_cancelled" (the run stopped at its deadline)
                                                   record.json state=failed ; status state=failed
    a child cancelled by its parent 1.2 s in       row t=0.2 state=cancelled
                                                   record.json state=cancelled ; status state=cancelled

In both, `child_spec` was on the row at admission (`kind=child`, the prompt, 4 allowed tools, the 5 s budget),
the child's own transcript starts with the row's prompt, and the row's settlement is the turn's.

ONE DEFECT FOUND AND FIXED BY THESE TWO RUNS. The turn first mapped a cancel by `host.subagent('self')`'s
`cancelled` field, and the 5 s run landed `cancelled` on the row while the runtime settled `failed`: that field
is `cancel_requested OR deadline_exceeded`, so an expired budget read as a caller's cancel - two processes, two
answers about one run. The label now comes from `cancel_requested`, the field the runtime's own `settle_view`
decides by (`rust/wa-capabilities/src/subagents.rs`), and both runs agree with the record afterwards.
