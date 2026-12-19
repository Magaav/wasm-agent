# The subagent dead-code listing (redesign step 8)

GOAL `Done when`: *"No zombie subagent code left in wa. Removed, not just unused ... plus a dead-code listing
that is empty."* This file is that listing. The rule it is kept to: **an entry is empty when nothing in it is
unexplained** - every name below is either REMOVED with the measurement that made it dead, or KEPT with the
measurement that says it is not.

Every verdict below was taken with a command over the whole tree (`lua/`, `rust/`, `scripts/`, `docs/`,
`jobs/`, `fixtures/`), because a Lua-only grep is how a live path gets deleted: the Rust runtime, the shell
scripts, the rows and the docs are all callers.

## 1. REMOVED in this step

| what | writers before | readers before | verdict and evidence |
|---|---|---|---|
| `orchestration_mode.M.delegated(ctx,sid)` and its local `same_turn(record,ctx,sid)` | none (a definition) | none in `lua/`, `rust/`, `scripts/`, `docs/` - the only hit outside the file was a Rust test fn named `with_the_flag_on_..._delegated()` | DEAD. Phase 6 made the mode permission only, so "did this conversation delegate in this turn?" decided nothing. Removed in `0047d5c69`. |
| the admission marker `orchestration-admitted:<session>` (`M.record_admission`, `M.admission`, `admitted_key`) | `lua/core/subagents.lua` at two call sites, on EVERY admitted start | `M.delegated` only (which is gone) - so after that deletion the marker was a store whose writes nothing read; the four row checks that read it were the last readers | DEAD once `delegated()` is gone. Removed in `0047d5c69`; the rows assert the marker is not written at all (same check count). |
| `codemode_policy.eligible`: `if child.id~='orchestration-worker' then return false end` | - | - | DEAD as a rule: the check three lines above already requires the child to hold `run` + read/write/edit/bash, and no shipped preset but `orchestration-worker` holds `bash` and `run` (`explore` = read/grep/ls/diagnose, `guest` = memory/skill). The id only decided for an operator's own authorized preset file, which is a lock set like any other. Removed in `c1f7307e6`; `scripts/test-spawn-locks.lua` (f) proves the locks decide under any name and fails on the old tree. |

## 2. KEPT, by name, with the measurement that says it is alive

| what | writers | readers (measured) | why it stays |
|---|---|---|---|
| `lua/core/orchestrator.lua` (the placement queue: `orchestration_tasks`, `orchestration_observations`, `orchestration_policy`) | `M.enqueue` from `lua/core/subagents.lua:1039` (a top-level start while the owner has placement enabled) and `:1396` | `wa_orchestrator_tick` every node tick (`subagents.lua:1946` -> `orchestrator.tick`), called by `rust/wa-capabilities/src/serve.rs:2876`; `agent_control.lua:344`; 15 entries of the generated refusal inventory name it (lua/core/refusal_codes.lua) | LIVE. A placement on a peer is the multi-node path of a start; deleting it deletes a feature, not a zombie. |
| `lua/core/agent_control.lua` and its `agent_control` rows | `record_control` for forks | `server.lua:701` (`children_of`), `subagents.lua:1863`, the `/subagents` tree | LIVE, and not a copy of child state: it reads the session row and the ledger, and adds only the fork link. |
| `child_completions` (the outbox, `lua/core/completions.lua`) | `M.watch` from six admission paths (`subagents.lua:1143,1331,1349,1459`, `orchestrator.lua:114,397`) | `M.tick` (the node tick), `wa_completion_run` (the queued wake), `M.status` (every receipt carries it) | LIVE: it is the delivery state machine on top of the one claim, not a second copy of the settlement. Step 5's session row holds the lifecycle; this holds "has the parent been told". |
| the per-session child SLOT (`subagents.M.slot_guard` / `slot_release`) | the admission (`M.start`) | the same admission, and `tool_policy`'s per-session limit | LIVE: the slot is a count in memory, not a table of child state. |
| the 16-action `subagent` tool beside `spawn(prompt, locks)` (`lua/core/tools.lua:506,526`) | - | the model, the `/subagents` route, the CLI | KEPT: the GOAL retires it **after its one-release window**, not in this step. |
| `route_task` / `M.record_route` / `M.routing` | `tools.lua:2022` | `/orchestration` reads it back (`M.control`), plus one telemetry event | KEPT: step 2's decision - the route is recorded as TELEMETRY for one release and gates nothing. |
| `M.route()` (returns nil) | - | `scripts/test-orchestration-mode.lua` (five texts) | KEPT: compatibility for old internal callers, still exercised by the mode row. |
| `M.is_task(text)` | - | `scripts/test-orchestration-mode.lua`, `scripts/test-prompt-cache.lua` | KEPT: it is the notice-classification vocabulary the rows speak (a `[Child completion notice]` is not a task); no production path routes on it any more and none should. |
| the `worker_followup_requires_report` branches on the `orchestration-worker` id (`subagents.lua:1420,1434`, `orchestrator.lua:355`) | - | the steer/message path | LIVE, narrowed 14/12 (factory-boring item 34): it refuses only a `message` (a NEXT turn) to a worker that has not reported - the task owner's REPORT CONTRACT, which no lock expresses. A `steer` of a RUNNING worker appends a requirement to the turn it runs and is decided by the steer lock alone (refusing it forced three cancel+restart cycles). |
| `wave_autoflush.relevant` (`child.profile=='orchestration-worker'`) and `completions.lua:359` (`packet.install`) | the wave's settlement record | `wave_deploy.lua` reads the install need | LIVE: the wave tracks the checkouts of task owners; widening it to every child would make an `explore` child's read-only checkout a deploy input. |
| `lua/core/agent.lua:1090` (the worker's instruction paragraph) | - | the child's system prompt | KEPT: the preset's own `instructions` carry the same brief, but the two texts are not identical, and a prompt paragraph is model-facing bytes the prompt fixtures judge. A prompt rewrite is its own change, not a deletion. |
| the Rust `record.json` runtime (pause/continuation prompt, the in-memory task cache) | `rust/wa-capabilities/src/subagents.rs` | the resume path, `docs/CHILD-TURN-PATH.md` | LIVE: the continuation prompt a pause writes is what a resumed child runs, and the runtime tests pin it. Step 5b named it as "what still depends"; this step measured it and left it. |
| the door's own surface (`spawn`, `start`, `control`, `status`, `await`, `result`, `list`, `lookup_session`, `events`, `profiles`, `capacity`, `cancel`, `resume`, `message`, `steer`, `runtime`, `self_state`, the row reads/writes, `narrow`/`preset`/`holds`/`locked`/`settlement`/`slot_guard`/`locked`/`record_tick`/`orchestrator_tick`) | `lua/core/subagent.lua` | `subagent().runtime` x3, `self_state` x1, `row`/`result_of`/`renew_lease`/`claim_delivery` x1 each, `dofile(...).control` x3 (measured with `grep -rhoE "subagent\\(\\)\\.[a-z_]+" lua/`), plus the rows and the runtime's three globals | KEPT: it is ONE entry point with named verbs, and the gate row `scripts/test-subagent-single-module.lua` pins the surface by name. The verbs are the API of the capability; "no call site outside the module uses this one yet" is not the same as "nothing may". |

## 3. REMOVED: the duplicate completion paths - the outbox is the one owner

The GOAL names `outbox wake vs onSubagentReturn hook` as a duplicate pair to retire. This section was PENDING on
the operator's choice between "the outbox notice" and "the hook's deploy instruction".

**Operator decision (Victor, 13/12/2026): merge into the outbox.** The completion outbox is the ONE owner of
"tell the parent a child settled", and it absorbed the hook's deterministic deploy verdict.

Measured before deleting (13/12 09:2x): the hook jobs were `enabled=0` on avell and openclaw, and no
`completion-wake-superseded` marker existed on avell, openclaw or nextcloud - so the outbox was already the only
delivering path everywhere measured, and deleting the hook changed no live delivery.

| what | verdict, and what replaced it |
|---|---|
| the `onSubagentReturn` job (`jobs/on-subagent-return.json`) and its source `jobs/subagent-return-observe.json` | REMOVED. `scripts/deploy.sh` no longer installs them; a node that has them in its job store keeps a disabled definition whose scripts the next deploy retires (`scripts/lib/retire-unshipped.sh` still lists `subagent-return-*`). |
| `scripts/subagent-return-hook.mjs`, `scripts/subagent-return-observe.sh`, `scripts/subagent-return-prepare.sh` | REMOVED. The verdict rule moved to `lua/core/deploy_verdict.lua`, run once at settlement by `settle` in `lua/core/completions.lua`, stored in the packet (`packet.deploy`) and printed in the `[Child completion notice]`: `deploy required` (shipped paths named) / `no install impact` (beside its measurement) / `cannot be computed` (with the reason). `scripts/check-deploy-shipped.mjs` carries its own copy of the predicate it checks the manifest with. |
| the `completion-wake-superseded` marker (`sync_completion_wake_marker` in `rust/wa-sentinel/src/jobs.rs`, called from the tick and from `job enable`/`job disable`) and the `"supersedes"` declaration it read | REMOVED. `supersedes` had no other reader. |
| the marker read and the `superseded` branch in `wa_completion_run` (`completions.lua`, was ~line 461) | REMOVED. A stale marker file is read by nothing; `scripts/test-completion-wake.cjs` writes one and still counts exactly one notice. |
| `scripts/test-subagent-return-hook.cjs` (`run_proof_fixture subagentReturn` in `scripts/test.sh`, `proof-verdict.cjs`) | REMOVED. Its three "must not lie" rules are ported to the outbox path in `scripts/test-settlement-once.lua` section 5: an unreadable or malformed shipped manifest, no merge base with `origin/main`, and unmeasurable uncommitted state are each `cannot be computed`; uncommitted shipped changes count; every case is one settle -> exactly one delivery. |
| the `subagent.return` row of the hook inventory (`lua/core/hook_events.lua`) | REMOVED; the `child_completion` row names the verdict. |

What was not done here: installed job stores still hold the two disabled definitions until an operator removes
them (`wa-sentinel job forget <id>`); nothing reads or delivers them.

## 4. How the listing is kept honest

* the gate row `scripts/test-subagent-single-module.lua` (264 checks over 240 `lua/` + 627 `rust/` files) fails
  when a file outside the module names the implementation, the row store, the runtime seam or an internal;
* it is a never-dropped core row now (`scripts/lib/fast-rows.sh`), so a narrowed landing run cannot skip it:
  a round that WRITES the file naming an internal is exactly the round that would otherwise never run it;
* a name deleted from this listing must leave no caller: the rule used here is `git grep` over the whole
  tree, and every REMOVED row above names the commit that carries the deletion and the row that pins the
  surviving behaviour.


## 5. REMOVED: the orchestration-routing pair, and the plan rule that made deleting it impossible

(The third PENDING block of this listing, kept as section 5 so sections 1-4 above keep their numbers.)

| what | writers before | readers before | verdict, deletion and pin |
|---|---|---|---|
| `scripts/test-orchestration-routing.lua` | - | nothing ran it: `scripts/fast-path.exclude` declared it not run ("lua error: ...:4: assertion failed!"), no row in `scripts/fast.sh` or `scripts/test.sh` named it | DEAD - its own text was the last reference to `orchestration_mode.M.admission()` (lines 18 and 24), removed by step 8. **Deleted in `d86cce90c`**, with its `scripts/fast-path.exclude` line and the module `row-orchestration-routing` that owned only it (`factory/module-map.json`). Pinned: `scripts/test-orchestration-mode.lua` (the mode is permission only, no effect is gated by a route) and `scripts/test-subagent-route.lua` (a child's route is the child's row, refused by name, never substituted); the row that proves the pair is gone is `scripts/test-fast-rows.sh` section 10. |
| `scripts/test-orchestration-routing.cjs` | - | nothing: no row in `scripts/fast.sh` or `scripts/test.sh`, and no generic `test-*.cjs` runner exists | DEAD for the same reason (it drove the same mode through native worker execution). **Deleted in `d86cce90c`**, with the module `shell-test-orchestration-routing`; `docs/ORCHESTRATION-MODE.md` and `skills/see-your-output/SKILL.md` named it as a live proof and now name the rows above instead. |

**The thing that actually blocked the deletion was the plan rule, and it is fixed in `1ca80cb29`.** The
narrowed plan is DERIVED from a change's paths, and every table it derives from outlives a file: the module
map still named the deleted row, and `scripts/fast-path.exclude` still named the excluded one. Requesting
either is a run that executes nothing - measured twice:

    fast_narrow:unknown_row: scripts/test-orchestration-routing.lua is not a row this run can execute
    fast: nothing ran; a plan that names a row this runner cannot execute has to be fixed, not obeyed

Under the engine (`factory/engine-selects = 1`) the same refusal was reproducible with no deletion at all:
with the `.lua` present and excluded, `scripts/required-rows.sh` printed module `row-orchestration-routing`'s
own check - that row - as a row (measured 2026-12-11, and it is the same answer that refused the deletion).
The rule now: `wa_fast_plan_drop_reason` (`scripts/lib/fast-rows.sh`) says why a plan may not ask for a name -
a `scripts/test-*.lua` this tree does not have (a row the diff deleted: in the base, not here) or one
`scripts/fast-path.exclude` declares not run - and `scripts/required-rows.sh` applies it, drops the name and
prints why. `wa_fast_row_filter` drops a request that names a deleted row (=`fast_narrow:dropped_deleted`)
and still REFUSES a row that exists and cannot run, and a name in no base at all: the "nothing ran" guard is
unchanged, and a plan emptied by dropping is a governed answer (every dropped row by name, then
`fast_narrow:empty_plan_after_drop`). The rule is pinned by `scripts/test-fast-rows.sh` section 10: a
throwaway git tree where a changed row is deleted does not refuse, an existing row declared not run still
refuses, and a name in no base still refuses.

No operator's choice was involved: the pair proved nothing, nothing ran it, and what it asserted is held by
the two rows named above. The completion-path duplicate in section 3 needed the operator's decision;
it was taken on 13/12/2026 (merge into the outbox) and section 3 records the removal.
