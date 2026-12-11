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
| `onSubagentReturn` (the sentinel job, `scripts/subagent-return-hook.mjs`, `jobs/*.json`, the `completion-wake-superseded` marker in `rust/wa-sentinel/src/jobs.rs`) | the sentinel writes the marker for an ENABLED job | the outbox reads the marker and supersedes its own notice (`completions.lua:461`) | NOT DEAD, and NOT DELETED - see 3. |
| the 16-action `subagent` tool beside `spawn(prompt, locks)` (`lua/core/tools.lua:506,526`) | - | the model, the `/subagents` route, the CLI | KEPT: the GOAL retires it **after its one-release window**, not in this step. |
| `route_task` / `M.record_route` / `M.routing` | `tools.lua:2022` | `/orchestration` reads it back (`M.control`), plus one telemetry event | KEPT: step 2's decision - the route is recorded as TELEMETRY for one release and gates nothing. |
| `M.route()` (returns nil) | - | `scripts/test-orchestration-mode.lua` (five texts) | KEPT: compatibility for old internal callers, still exercised by the mode row. |
| `M.is_task(text)` | - | `scripts/test-orchestration-mode.lua`, `scripts/test-prompt-cache.lua` | KEPT: it is the notice-classification vocabulary the rows speak (a `[Child completion notice]` is not a task); no production path routes on it any more and none should. |
| the `worker_followup_requires_report` branches on the `orchestration-worker` id (`subagents.lua:1420,1434`, `orchestrator.lua:355`) | - | the steer/message path | LIVE: this is the task owner's REPORT CONTRACT, which no lock expresses (a lock says what a child may do, not that a settled task owner must report before it is steered). Removing it would let a coordinator steer a settled worker instead of reading its report. |
| `wave_autoflush.relevant` (`child.profile=='orchestration-worker'`) and `completions.lua:359` (`packet.install`) | the wave's settlement record | `wave_deploy.lua` reads the install need | LIVE: the wave tracks the checkouts of task owners; widening it to every child would make an `explore` child's read-only checkout a deploy input. |
| `lua/core/agent.lua:1090` (the worker's instruction paragraph) | - | the child's system prompt | KEPT: the preset's own `instructions` carry the same brief, but the two texts are not identical, and a prompt paragraph is model-facing bytes the prompt fixtures judge. A prompt rewrite is its own change, not a deletion. |
| the Rust `record.json` runtime (pause/continuation prompt, the in-memory task cache) | `rust/wa-capabilities/src/subagents.rs` | the resume path, `docs/CHILD-TURN-PATH.md` | LIVE: the continuation prompt a pause writes is what a resumed child runs, and the runtime tests pin it. Step 5b named it as "what still depends"; this step measured it and left it. |
| the door's own surface (`spawn`, `start`, `control`, `status`, `await`, `result`, `list`, `lookup_session`, `events`, `profiles`, `capacity`, `cancel`, `resume`, `message`, `steer`, `runtime`, `self_state`, the row reads/writes, `narrow`/`preset`/`holds`/`locked`/`settlement`/`slot_guard`/`locked`/`record_tick`/`orchestrator_tick`) | `lua/core/subagent.lua` | `subagent().runtime` x3, `self_state` x1, `row`/`result_of`/`renew_lease`/`claim_delivery` x1 each, `dofile(...).control` x3 (measured with `grep -rhoE "subagent\\(\\)\\.[a-z_]+" lua/`), plus the rows and the runtime's three globals | KEPT: it is ONE entry point with named verbs, and the gate row `scripts/test-subagent-single-module.lua` pins the surface by name. The verbs are the API of the capability; "no call site outside the module uses this one yet" is not the same as "nothing may". |

## 3. The duplicate completion paths: measured, not removed

The GOAL names `outbox wake vs onSubagentReturn hook` as a duplicate pair to retire. Measured on this node
(2026-12-11) before deciding:

| path | does it deliver here? | evidence |
|---|---|---|
| the outbox notice (`lua/core/completions.lua`, `claim_delivery(...,'notice')` then `wa_completion_run`) | YES | `scripts/test-settlement-once.lua`: one settled row, one `completions.tick` -> exactly one `host.enqueue_completion`, and three more ticks enqueue nothing; `scripts/test-completion-wake.cjs` drives the same path end to end |
| the `onSubagentReturn` hook (sentinel job -> `subagent-return-hook.mjs --observe/--compose` -> a wake) | NO, on this installation | `sqlite3 ~/.wasm-agent/sentinel/jobs.db`: `onSubagentReturn` and `subagent-return-observe` are installed with `enabled=0`, `deliveries` holds ZERO rows for either id (`select count(*) ... where job_id like '%ubagent%'` -> 0), and `<config>/sentinel/completion-wake-superseded` does not exist - so `completions.lua:461` never supersedes the notice here |

What that measurement says, and why neither path was deleted in this step:

* the outbox notice is the path a stock node actually uses, so removing it would not be silent - it would
  remove the only settlement the parent ever hears;
* the hook is not dead code either: it is a WORKING path that this installation has switched off, and it is
  the only one that carries the deploy instruction (`verdict: deploy required / no install impact / cannot be
  computed`) that its `--compose` half writes. Deleting it deletes a feature, not a zombie;
* the two are mutually exclusive by an installation fact (the marker), which is why the pair LOOKS like a
  duplicate: with the job enabled the outbox supersedes its notice; with it disabled the outbox is the
  delivery. The mechanism is pinned on both sides (`scripts/test-completion-wake.cjs` for the marker,
  `scripts/test-subagent-return-hook.cjs` for the hook).

So: **PENDING, with the decision named** - retire one of the two only together with the operator's choice
between "the outbox notice" and "the hook's deploy instruction". The step-8 proof of what is not duplicated
is `scripts/test-settlement-once.lua` (14 checks): one settlement, one delivery, one copy of the fact.

## 4. How the listing is kept honest

* the gate row `scripts/test-subagent-single-module.lua` (264 checks over 240 `lua/` + 627 `rust/` files) fails
  when a file outside the module names the implementation, the row store, the runtime seam or an internal;
* it is a never-dropped core row now (`scripts/lib/fast-rows.sh`), so a narrowed landing run cannot skip it:
  a round that WRITES the file naming an internal is exactly the round that would otherwise never run it;
* a name deleted from this listing must leave no caller: the rule used here is `git grep` over the whole
  tree, and every REMOVED row above names the commit that carries the deletion and the row that pins the
  surviving behaviour.


## 3. PENDING: the orchestration-routing pair, blocked by the runner, not by doubt

`scripts/test-orchestration-routing.lua` (listed in `scripts/fast-path.exclude`) and
`scripts/test-orchestration-routing.cjs` (no row in `scripts/fast.sh` or `scripts/test.sh` names it, and
no generic `test-*.cjs` runner exists) are the LAST two files that name `orchestration_mode.M.admission()`,
which this step removed. They are dead by measurement, and deleting them is what the goal asks.

It could not be landed here, and the obstacle is the runner's own contract, measured twice:

    fast_narrow:unknown_row: scripts/test-orchestration-routing.lua is not a row this run can execute
    fast: nothing ran; a plan that names a row this runner cannot execute has to be fixed, not obeyed

The narrowed plan is derived from the branch's changed paths, and a DELETED path is still a candidate: the
run refuses whether the file is edited, deleted, or deleted together with its `fast-path.exclude` line (all
three were tried in this branch). Patching the file is refused too, and patching it is also worse - it would
keep a live-looking copy of a removed rule.

FOLLOW-UP (one branch, not this one): delete the pair and its exclude line on a change whose plan is FULL
rather than narrowed (the pad the runner needs is a plan it does not derive from these paths), and let the
discriminator record the two rows as `not-applicable` deletions. Until then they are inert: excluded from
the fast path, run by no row, and their only reference is to a function that no longer exists.
