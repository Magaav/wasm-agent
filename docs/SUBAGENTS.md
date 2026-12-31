# Local subagents

The [orchestrator workspace](ORCHESTRATOR-WORKSPACE.md) extends this facade with
ordered remote placement and direct follow-up messages in the same child session.
Original local profile and ownership restrictions remain authoritative.

A **subagent** is a supervised child task with its own fresh context and its own
execution state. It runs a child *run*, in a child *session*, and is owned by a
parent run or job delivery. It is not a job (an automation definition), not an
operation (an external process) and not a run in the parent's session. The
canonical definitions are in `ARCHITECTURE.md` §6 and `docs/EXECUTION.md`; this
file specifies the local implementation.

**This section is the design as it now stands after the subagent redesign; the sections below are the local implementation record, and where the two differ this section wins.**

# Subagents: a session with locks

This is the design as it now stands, after the redesign (mission
`/home/victor/Work/missions/subagent-redesign/GOAL.md`). It replaces the profile-and-routing model
described in the older sections below.

## Three things only

1. **A session.** One kind of thing. A child is a session with `parent_session_id` set, and its
   lifecycle lives on that row (`kind`, `child_id`, `profile`, `state`, `result`, `error`,
   `run_started_at`, `settled_at`, `lease_until`, `last_progress_at`, `delivered_at`,
   `delivered_via`, `timeout_s`, `host_pid`, `host_boot`), written by the runtime and read by every
   process. `lua/core/child_state.lua` owns the row: leases, `lost`, the one delivery.
2. **`spawn(prompt, locks)`.** The parent chooses the child's locks, and a lock can only NARROW what the
   parent holds (`lua/core/subagents.lua`, `M.narrow` / `M.preset`). An unknown lock key is refused; a
   tool, path, node, budget or permission the parent lacks is refused by name together with what the parent
   does hold.
3. **One event.** When the child settles, the parent gets one completion and reads the child's session.
   Delivery is a single compare-and-set on `delivered_at`, so an `await`, a `result` and a notice claim it
   once between them.

## The locks

| lock | what it means | how it is enforced |
|---|---|---|
| `tools` | the tool names the child may use; a subset of the parent's and of the preset's | at admission and in the child's own dispatch |
| `paths` | absolute roots the child may write | `write`/`edit` by name; `bash` by containment: the shell runs in a mount namespace whose only writable places are those roots (`lua/core/bash_containment.lua`) |
| `nodes` | the destinations a placement may choose from; never chooses one | at placement |
| `budget` | time, tokens, model | at admission and at each step boundary |
| `may_land` | may land (the `integrate` path / the factory door's request) | `lua/core/integrate.lua` requires it; only a parent holding it can grant it |
| `may_spawn` | may start a child from inside a script, once, as the script's last effect | the dispatch fence, then `subagent.start` |
| `build` | may **queue** for the node-wide build lock; never a bypass of it. Default false | the grant reaches the child's shell as `WASM_AGENT_BUILD_LOCK=queue` (`refuse` without it), and `scripts/lib/build-target.sh` answers `build_lock_not_granted` by name |
| `steer` | may be steered mid-run by the session that started it. Default false | `lua/core/subagents.lua` reads the child's durable spec and answers `steer_not_granted`; `message` after it reports still works |

The law these two rows follow (docs/EVOLUTION-PLAN.md section 1): **default-deny, parent-grantable,
recorded.** Every restriction starts as a default the layer ABOVE may lift for the layer BELOW - operator
over master, master over session, session over subagent - one step, never sideways, never for itself. Only
the calling layer may set a lock and only for the child it starts; a grant is a fact in the child's receipt
(`receipt.locks`), so who allowed what always has an answer afterwards. `build` buys the right to
QUEUE for the shared lock, never to bypass it.

A lock never grants **deploy, Sentinel or `/update`**: those stay operator guards.

**What containment is and is not** (measured, `bash_containment.lua`): it is a boundary on WRITES — a write
outside the locked roots fails inside the command (`Read-only file system`), and `mount --bind` inside the
sandbox is refused. It is NOT a read boundary (`--ro-bind / /` keeps the node readable; read is the
`tools` lock's business), not a chroot, and not a security boundary: sockets of running services, the
network and setuid helpers remain reachable. A node that cannot start the sandbox REFUSES the command by
name (`bash_path_lock_unavailable`) instead of running it unconfined.

## Profiles are saved lock presets

`explore`, `orchestration-worker`, `guest` and an operator's own files are PRESETS: a lock set with a
name. A preset is data, never authority - it is clamped against what the caller holds (`M.preset`), so
`orchestration-worker` lands only because the session handing it out holds `may_land`.

## Orchestration mode is permission

The mode is one question: `may this session start a child?` With it on, `spawn`/`subagent` are declared
from the start and no routing decision is required. With it off, a start is refused by name
(`subagent_not_allowed`) and every other call runs directly. There is no routing gate, no `route_task`
requirement: `route_task` survives one release as optional telemetry.

## One module, and its gate

The capability is `lua/core/subagent.lua` (the door) over `lua/core/subagents.lua` (implementation) and
`lua/core/child_state.lua` (the row). Other modules reach it only through the door; the runtime boots the
door. `scripts/test-subagent-single-module.lua` is the gate: it fails when a file outside the module names
its internals, calls `host.subagent` directly, or loads the implementation by path - and it is a
never-dropped row in the fast path.

What still legitimately survives is listed, with the reader that keeps it alive, in
`docs/SUBAGENT-DEAD-CODE.md`.

## The envelope, in one line

> A subagent is a session with a parent: `spawn(prompt, locks)` narrows what you hold, and one event comes
> back when it settles.

## The seam: Rust owns lifetime, Lua owns policy

| Concern | Owner | Where |
| --- | --- | --- |
| OS thread, capacity, cancellation flag, deadline, durable record, `await` | Rust | `rust/wa-capabilities/src/subagents.rs` |
| Profile, tool allow-list, prompt, budgets, ownership derivation, child loop | Lua | `lua/core/subagent.lua` (the one entry point), `lua/core/subagents.lua`, `lua/core/agent.lua` |
| Lease on the provider call | Rust (deadline) + Lua (between steps) | `host.http*` reads the thread-local task context |

Rust never decides what a child may do; Lua never owns a thread or a record. A
child is run by a fresh, registered interpreter factory (`subagents::set_factory`
in `main.rs`), not by reusing the serve interpreter and never by `/chat`.

## Host and Lua API

```
host.subagent(action, args_json) -> JSON
  start    -> durable launch receipt {subagent_id, state:"accepted", settled:false,
              session_id, queue_position, profile, depth, note}
  status   -> one task view (owner-scoped)
  list     -> {subagents:[...]} for the caller (owner-scoped)
  result   -> terminal view with result, or the non-settled view
  await    -> bounded native wait; terminal view, or a deferred still-running view
  cancel   -> a request; the view is not necessarily settled yet
  self     -> {cancelled, cancel_requested, deadline_exceeded} for the child thread
  resolve  -> the child an idempotency key already owns, without a second run
```

### ONE ENTRY POINT: `lua/core/subagent.lua`

Everything about a child is reached through **one surface**, `lua/core/subagent.lua`. Other modules call it;
none of them keeps its own copy of a child's state, dofiles the implementation, or calls `host.subagent`:

```
spawn/start      subagent.spawn(args, ctx)   subagent.start(args, ctx)   subagent.control(args, ctx)
collect          subagent.status / .await / .result / .list / .lookup_session / .events / .profiles / .capacity
cancel, resume   subagent.cancel(id, ctx)    subagent.resume(args, ctx)  subagent.message / .steer
completion       subagent.watch(id, ctx)     subagent.completion(id, owner)
row              subagent.row / .row_by_session / .view / .reap / .reap_expired / .live_children / .in_tree
                 subagent.result_of / .claim_delivery                     (the ONE delivery compare-and-set)
row writes       subagent.claim / .renew_lease / .settle / .set_spec / .spec / .backfill
policy           subagent.narrow / .preset / .holds / .locked / .resolve_profile / .selection / .settlement
                 subagent.RETRYABLE_ADMISSION / .LOCK_KINDS / .LOCK_ORDER
runtime seam     subagent.runtime(action, args)   -- the runtime's own record, unmerged and unclaimed
                 subagent.self_state()            -- the child's own cancel/deadline view
slots, tick      subagent.slot_guard / .slot_release / .orchestrator_tick / .record_tick / .selfloop_tick_state
```

The three globals the runtime calls by name on a fresh interpreter come from that file too, because loading
the implementation is what publishes them: `wa_subagents(body, session)` (HTTP control, `POST /subagents`),
`wa_subagent_run(receipt_json)` (the child entrypoint, never model-callable) and `wa_orchestrator_tick()`
(the node's placement tick). `rust/wa-host/src/main.rs` boots `lua/core/subagent.lua` - not the
implementation - for every interpreter it builds.

The capability is three files plus the runtime behind `host.subagent`: `lua/core/subagent.lua` (the door),
`lua/core/subagents.lua` (the policy and the verbs), `lua/core/child_state.lua` (the lifecycle on the
child's session row), `rust/wa-capabilities/src/subagents.rs` and `subagents/session_row.rs`. The door's own
header says what it deliberately does **not** own: deploy/install/restart, Sentinel and `/update`, and the
landing decision (`may_land` is reported, `integrate` decides). None of those is a lock any session, parent
or child, can grant.

**The gate**: `scripts/test-subagent-single-module.lua` fails when a file outside the module names the
implementation or the row store, calls `host.subagent`, reaches the implementation's internal names, or has
an interpreter loader boot the implementation by path. It reads the tree itself (`git ls-files`), so a new
file is covered the day it is added, and it strips comments first (a comment that names the implementation is
documentation, not a call). Test rows under `scripts/` are out of scope on purpose: they drive the
implementation directly, which is how its verbs are pinned.

`ctx` is built by the server. **No owner, depth or allowed-tool list is read from
a request body.** The HTTP facade resolves the user from the authenticated session
and the node's role (`nodes.is_master()`); the tool path passes the running
agent's `(user_id, role, session_id, run_id, node_id)`.

### Route and health wiring (owned by whoever edits `serve.rs`)

- Add `"/subagents"` to the independent control routes (`is_read_route`), like
  `/jobs` and `/operation`, so inspecting or cancelling a child never queues
  behind the run it is inspecting.
- Dispatch: `POST /subagents` → `wa_subagents(body, session)`; `GET /subagents`
  → `wa_subagents("{}", session)`.
- `/health` should include `subagents: crate::subagents::health()` (active tasks,
  owners, states, capacity; no prompts or transcripts).

## Profiles

The Engine's **tasks** panel lists owner-scoped children with their objectives,
parent conversations, state and result. **New child task** starts work using an
approved profile and the selected model. Retrying an unanswered submission uses
the same idempotency key while the form is unchanged. Switching conversations
does not cancel any work. Cancellation targets one child or ordinary run.

Interrupted ordinary runs appear as `unknown`; queued requests recovered before
execution appear as `not_started`. Inspect the preserved request and paginated
output before deciding whether to continue. This panel controls the local node;
remote placement remains a separate capability. Run discovery covers the recent
conversations returned by the sessions endpoint, not an unbounded history search.

The sessions transcript offers **Fork here** at an explicit message boundary.
The server refuses incomplete tool exchanges and workspace allocation failures.
Fork ancestry is separate from delegated parentage; neither forks nor cancellation
roll back files or external effects.

Profiles are local approved JSON files at `<config>/subagent-profiles/<id>.json`
(`config` is `host.paths().config`, i.e. `~/.wasm-agent`). Ordinary built-ins live
in Lua and are narrow: `explore` (read-only) and `guest` (its own memory only).
There is no duplicate database source of truth. The reserved `orchestration-worker`
is a shipped broad profile usable only by a local operator with explicit conversation
mode on; it cannot be overridden by a profile file.

A profile is a SAVED LOCK PRESET, not an authority. `spawn(prompt, locks)` resolves the id to a lock
set (`tools`, `paths`, `nodes`, `budget`, `may_land`, `may_spawn`, and the law's `build` and `steer` - those
two are granted per child and never saved by a preset), clamps it to what the caller holds,
and then narrows it with the explicit `locks`; a lock that widens is refused by name, and so is a lock
naming something the preset does not save. Landing follows `may_land` (granted only by a parent that
holds it), and the `orchestration-worker` preset is the one that saves it. See
[ORCHESTRATION-MODE.md](ORCHESTRATION-MODE.md).

A `paths` lock is the one lock that also changes HOW a command runs. `write` and `edit` refuse a path
outside the roots by name; `bash` (and an `operation start`, which is the same command through the
supervised door) runs inside a MOUNT NAMESPACE built with bubblewrap, whose only writable places are the
locked roots plus a private `/tmp`, with `$HOME` and the session's own directory bound read-only. A write
outside the roots then fails inside the command (`Read-only file system`), not in a report afterwards - and
`mount --bind` inside it is refused, because the user namespace maps this uid to itself. What it does NOT
do, said plainly: the node's files stay READABLE inside the sandbox (read is a `tools` lock's business, not
`paths`); it is not a chroot against a determined command (a socket of a service the node runs, or a
`remote` shell on another node, reaches past the mounts); and the toolchain's own caches under `$HOME` are
read-only in there. A session with no `paths` lock pays nothing - the module returns the command unchanged.
When the sandbox cannot start (no bubblewrap, a kernel that refuses unprivileged user namespaces, a locked
root that is gone, a platform with no mount namespace) the call is refused by name,
`bash_path_lock_unavailable`, with the node's own reason, and the command does not run: a silent unconfined
fallback is the bug this rule exists to remove. The mechanism, what was measured on this node and every
limit above are in `lua/core/bash_containment.lua`; the row that proves it is
`scripts/test-bash-path-lock.lua`. It has no child/desktop/remote
or supervisor tool and owns only implement/verify/integrate/report. See
[ORCHESTRATION-MODE.md](ORCHESTRATION-MODE.md). Ordinary built-ins remain narrow.

```json
{
  "schema_version": 1,
  "id": "worker",
  "description": "A bounded task that may edit files and run a shell.",
  "operator_authorized": true,
  "instructions": "Do the task you were given, then stop.",
  "allowed_tools": ["read", "grep", "ls", "diagnose", "write", "edit", "bash"],
  "resources": {},
  "limits": {
    "max_depth": 0,
    "timeout_seconds": 900,
    "max_output_bytes": 131072,
    "max_tokens": 400000,
    "max_cost_usd": 0.50
  }
}
```

Rules, each enforced in `lua/core/subagents.lua`:

- **`allowed_tools` is exact.** Filtered into the schema the child is offered
  (`tools.all_for`) *and* re-checked in `tools.dispatch`; a tool the model asks
  for but the profile did not name is `capability_not_in_profile`.
- **A profile can only narrow.** Every allowed tool must be in the *caller's* own
  schema list, or the start is refused (`profile_exceeds_caller:<tool>`). A guest
  cannot name a profile that reads files, runs a shell or reaches the network.
- **Broad tools need an operator.** A profile naming `bash`, `shell`, `client`,
  `remote`, `write`, `edit`, `spell_save`, `spell_run` or `spell_export` must set
  `operator_authorized: true`; otherwise the start is refused
  (`profile_not_authorized:<tool>`). `worker` is never a default.
- **Nesting is bounded by depth layers.** `subagent` is refused inside a child profile, and a
  child context cannot call the facade at all. A child delegates with `spawn` when its locks hold
  `may_spawn` (the lock carries the `spawn` tool). A spawn call's `depth` sets how many nested
  layers the child's tree may use: default 2 (a child may spawn children, and those may not spawn),
  maximum 5 (`WASM_AGENT_SUBAGENT_MAX_DEPTH` moves the ceiling); a child can only narrow the
  depth its parent granted.
- **Cost fails closed.** `max_cost_usd` requires known model rates; an unpriceable
  model refuses the start (`cost_budget_requires_rates`) rather than pretending a
  dollar bound.
- **Selection is per field: explicit request, approved profile default, legacy
  fallback.** Omitted or empty `model` and `reasoning` use the profile's values;
  profiles without those values inherit the caller's actual model/reasoning
  (model falls back to node settings when the caller has none). `provider` uses
  the profile's value, else the active configured route. All models offered by that route are
  available to workers by default. Discovery uses declared, cached and local
  catalogue data. An explicit model absent locally can trigger a provider
  catalogue lookup. Reasoning must be supported by the model.
  To exclude models from subagents across routes, set
  `WASM_AGENT_SUBAGENT_BLOCKED_MODELS=model-a,model-b` in `~/.wasm-agent/env`
  and restart the relevant processes. Exact model IDs apply to explicit,
  profile and inherited selections, including profile `approved_models`.
  A blocked default fails explicitly without substitution. The old
  `WASM_AGENT_SUBAGENT_MODELS` allowlist is no longer needed.
  A child may be placed on another route this node holds a credential for: the
  route and model become the CHILD session's own selection (`session_selection`,
  `lua/core/state.lua`), so neither the caller's session nor the node default
  moves. A route with no credential here refuses with
  `provider_route_unavailable:<id>`; nothing is substituted.
  Unsupported model/route pairs refuse, never substitute. Ordered placement
  resolves these fields before serializing them; both local and remote admission
  revalidate them against approved destination policy. Parent settings remain
  unchanged. Message continuations copy the admitted native snapshot; steering
  and reconciliation do not reselect model or reasoning.

General operator profiles have no implicit cumulative token/cost cap. Omit
`max_tokens` / `max_cost_usd` for unlimited; explicit numeric limits (including
zero as a zero-spend ceiling) remain enforced. Specialist/guest limits are not
removed. `profiles` exposes declared and effective model approvals, reasoning
choices, defaults and budget semantics without granting new approvals.

Subscription inference has a separate 3600s request safety deadline rather than
the 300s shell default. `WASM_AGENT_SUBSCRIPTION_TIMEOUT` overrides it (1–86400s),
then `WASM_AGENT_LLM_TIMEOUT` for compatibility. Child task deadlines and cancellation
still apply. Risk: a hung provider can occupy capacity longer; explicit deadlines
and cancellation remain available. No failed call or external effect is auto-replayed.

## Context, transcripts and budgets

- A child gets a **fresh, lean context**: the mandatory boundary rules, the
  profile instructions, the environment, its exact tool list and its budgets. It
  never receives the parent transcript, automatic memory, skills it was not
  allowed, or the operator instruction file (`AGENTS.md`). The boundary rules are
  not optional and cannot be removed by a profile.
- A child writes to its **own session** (`sessions.parent_session_id` links it to
  the parent). The parent transcript is never written by a child; `ensure_session`
  excludes child sessions so a normal turn cannot land in one.
- Budgets (`timeout_seconds`, `max_tokens`, `max_cost_usd`, `max_output_bytes`)
  are enforced in the child loop and by the runtime's deadline. Before admission,
  the initial system prompt, tool schemas and bounded task/context use the same
  first-call token estimator; when that estimate alone exhausts `max_tokens`,
  start refuses with the estimate and limit, before a child session or provider call.
  Child compaction reserves estimated summary input plus maximum output against
  the same per-run token/cost caps before inference, charging the full reservation
  even when usage is missing. This conservative reservation is not provider billing.
  Original rows survive; a valid checkpoint is required before advancing coverage.
  Later context growth and provider usage remain subject to the child-loop check;
  an estimate is not a tokenizer guarantee. Output over the byte budget is
  truncated with a visible marker; token/cost overruns stop with a named error.
- A guard stop (the progress guard: a repeated call, or rounds that changed nothing) preserves its
  incomplete assistant draft, writes the session's notes checkpoint first so the continuation is warm,
  settles the child as `failed` with the guard's own named reason (`guard_repeated_calls`,
  `guard_no_progress`, or an operator's `runaway_guard` ceiling), and carries that reason into the
  parent's completion notice. A normal final answer remains `completed`; cancellation remains `cancelled`.
- When a child settles, the coordinator is woken with a **settlement evaluation packet** rather than a
  bare status line: the child's id, profile, model and provider, its state and error, its session and
  measured duration, the usage and cost the receipt recorded, and the artifact facts of its own
  checkout (path, branch, whether that branch is pushed, its head against `origin/main`, and how many
  files are dirty or untracked). The packet is assembled deterministically by the outbox `tick` - no
  model, no idle node, no coordinator turn - and travels in the wake body, so evaluation starts from
  evidence instead of a fetch, and survives a restart. Nothing measured is reported as a zero: an
  absent measurement says so (`available: false` with a reason).
- A settlement is woken only where a judgement is still owed: a completed delivery to evaluate, or a
  failure/lost run needing a recovery decision. A child whose profile recorded its own decision
  (`"settlement": "self_reported"`, declared in the profile file) and which left nothing to review is
  **skipped, with the reason written on its outbox row** - a silent skip would be indistinguishable
  from a lost wake. A failure is never skipped, whatever the profile says.

### Action-specific idempotency keys

The model-facing tool and `idempotency_key` property descriptions explicitly
require a non-empty key for `message`, `steer` and `steer_session`. The key stays
optional for `start` and is not needed for read-only actions; it must not be made
globally required. The internal `resolve` action also requires the key it looks up.
The native facade remains authoritative: missing keys refuse before follow-up or
steering admission. Reuse a key only for the same request, retain its receipt,
and inspect unknown effects instead of resubmitting them with a new key.

These action-specific requirements are documented in the ordinary schema text,
without adding provider-dependent conditional-schema keywords or relaxing runtime
validation. `scripts/test-subagent-message-contract.cjs` checks source and embedded
help/wire parity, missing-key refusal, key forwarding and durable steering deduplication.

### Bounded explicit inspection

`subagent session` and the `session` tool default to the newest eight messages
within a 16,000-byte encoded page. `limit`, `byte_limit`, and `view` are explicit
inspection controls, not changes to the child's model context. Rows always remain
chronological. `next_before_seq` traverses older evidence; child incremental
reads use `after_seq` and `next_after_seq` to return the earliest unseen rows,
never skipping a middle page. Oversized rows carry an `evidence` address for
owner-checked `message_id` / `byte_offset` / `message_version` exact JSON retrieval.
No transcript is summarized, deleted or rewritten by inspection.

## Scheduling, waiting and recovery

- The runtime has a **separate bounded pool**: `WASM_AGENT_SUBAGENT_CONCURRENCY`
  (default 2) executing children, plus `WASM_AGENT_SUBAGENT_QUEUE_DEPTH` (default
  6) admitted-but-waiting. Over that, `start` refuses with `queue_full`: an
  explicit refusal, never invisible loss. Child inference therefore cannot consume
  a reserved interactive HTTP worker.
- A settlement that already carries a verdict of "needs judgement" is claimed by the outbox in its
  own pass, ahead of the general scan and independent of the scan cursor, so a wake refused for
  capacity is retried on the next `tick` instead of waiting for the cursor to come round to its row
  again. The wake itself is still admitted through the scheduler as background work: its own
  conversation's order (one writer per conversation) and the interactive reserve are untouched.
- `await` is **one bounded native wait** on a condition variable; it never makes
  the model poll. A caller waits on its own worker while the child runs on the
  subagent pool, so a parent waiting for a child does not hold the capacity that
  runs the child. Because a child does not hold `subagent` (it delegates with `spawn`, which
  returns a receipt and wakes its session on completion), there is no nested `await` and so no
  nested-wait deadlock. The wait reports progress to the node-thread heartbeat and
  returns a deferred receipt at its bound; a parent run cancellation interrupts it
  as `await_interrupted` without cancelling the independently supervised child.
- **A child session has one writer, durably.** A `message` continues *its* child's
  session, with the new message as its prompt, not a replay of the original
  prompt or context. Grants still come from the admitted session. Only the task
  owning the current row may update its lease or settlement. The new task chains to the tail (`after_id`) and waits for that task to
  settle before it takes an execution slot, so a queued follow-up inherits the
  session's transcript by design and never runs beside its predecessor. The chain
  is additionally checked against the durable records, not only against this
  process's map: an unsettled task in the same session that this process cannot
  account for - a second process sharing the runtime home whose successor was
  admitted after this process read the records - refuses the second writer with
  `session_tail_unobserved:<subagent_id>` instead of sharing the session. The
  refusal names the occupant and is retryable once that task settles; a fresh
  child, which gets its own session, is unaffected. The check reads the records of
  this runtime home on a continuation, so its cost grows with the number of stored
  child records.
- Cancellation is a **request** until settlement. The cancel flag is read by the
  provider reader at each streamed chunk (a native effect on I/O), and the child
  loop checks it between steps. A cancel that arrives while the provider is quiet
  lands at the next chunk or at the child's deadline.
- **A subagent is a session (`kind='child'`); its lifecycle is on its session row** (phase 1 of the
  subagent redesign). The runtime writes every transition onto the child's row in the node's ledger
  (`rust/wa-capabilities/src/subagents/session_row.rs`): `state` (queued, running, paused, completed,
  failed, cancelled, lost), `result`, `error`, `run_started_at`, `settled_at`, `lease_until`,
  `host_pid`/`host_boot`, `timeout_s`; a settled row is final. `status`, `result`, `await`, `list` and
  `lookup_session` read that row whenever this process's runtime does not hold the task, so a child
  the CLI started is visible to `wa serve` and the reverse (`lua/core/child_state.lua`). The task table
  keeps execution only: the thread, the cancel flag, the resume blob. `cancel` of a child another
  process executes is refused by name (`subagent_runs_in_another_process`).
- **Lease and `lost`.** A running child renews `lease_until` at each step boundary (not each tool
  call; `WASM_AGENT_CHILD_LEASE_S`, default 120). A queued/running row whose lease expired is settled
  `lost`, with its reason, when its host process is gone, when that pid re-executed itself (a newer
  boot is recorded for it), or when the run passed its own timeout plus a grace; a live host keeps
  its child running past an expired lease. A lost child frees its parent's slot and is delivered once
  like any settlement. `unknown` is never a model-facing state.
- **One delivery.** `delivered_at`/`delivered_via` is a single compare-and-set: an `await` or a
  `result` that returns a settled child claims it (`await`/`result`), the completion notice claims it
  (`notice`) before it is enqueued, and a settlement already delivered is skipped by the outbox with
  its reason. The packet's report is read from the row's `result` when a `status` receipt carries none.
- Rows of children admitted before this existed are backfilled once from their records
  (`child_state.backfill`, meta key `child_state_backfill:v1`); a settlement whose completion row is
  not still waiting is marked delivered (`backfill`) so nothing is re-announced. `child_completions`
  stays the outbox and the old tables are kept; nothing is dropped.
- A `running`/`accepted` record left by another boot is `unknown` to that runtime's own table, with
  no replay; the facade answers from the session row instead. Durable records live at `<data>/subagents/<id>/record.json`; the record
  keeps the resolved spec, the terminal result and its `accounting` - the provider
  and model that served the run and the provider-reported prompt/completion/cache/
  cost totals, with `usage.available=false` and a reason when nothing was reported
  (never a zero) - but is never injected into model context.

## Lifetime, CLI and exits

The registered factory builds a fresh interpreter for both serve and ordinary CLI
runs. A factory that fails to load its modules prints the error and continues, so
a spawned child settles as `failed` instead of taking the process (and its
siblings) down. A CLI process that exits while children are running leaves their
records in `running`; the next process reads them as `unknown`, never as success
and never as an automatic retry.

## Tests

- `cargo test --manifest-path rust/Cargo.toml -p wa-capabilities subagents::` — durable receipt, idempotency under a
  simultaneous-start barrier, owner scoping, capacity/overflow, cancel-wins-label,
  restart-unknown, corrupt-record quarantine, the strict health shape and
  socket-shutdown wakeup.
- `node scripts/test-subagents-policy.cjs [wa-binary]` — isolated profile
  validation (including empty `allowed_tools` and malformed/negative limits),
  caller clamping, the empty-ceiling rule, operator authorization, schema/dispatch
  parity and the lean prompt. Includes `scripts/test-subagent-selection.lua`
  for omitted/explicit/partial selection, legacy fallback, compatibility refusals,
  durable local/remote placement fields and follow-up routing. Model-free.
- `node scripts/test-subagents.cjs <wa>` — mock-inference integration: start,
  await, idempotency, per-user isolation, cancellation on provider I/O,
  **silent-provider cancellation** and delayed first token, queue overflow, tool
  denial, restart-unknown, independent transcripts, the ordinary-run parent tool
  path, an over-budget prompt making zero provider calls, and a provider that
  reports no usage being stopped by its reservation. Zero paid inference.

## Lightweight discovery

For model tool follow-up, reuse the exact recorded subagent/dispatch or native
attempt ID unchanged: `status` needs one direct owner-checked lookup, not a `list`
scan. A child session ID is not a task ID; never guess or strip its `child:` prefix.
Only when the task ID is missing, use the model tool's read-only `lookup_session`
with explicit non-empty `conversation_id`. Check its latest identity/state and
current authority/profile/model/reasoning before an authorized follow-up. Lookup
is not permission to message an active task owner; uncertainty still requires
explicit reconciliation. Mutating actions do not auto-resolve session IDs.

The private `test-subagent-message-contract.mjs` proof asserts source/standalone
embedded schema and Responses help parity, old-help failure, and one exact-ID
model status lookup without registry discovery. Existing selection/native tests
retain latest-tail, cached remote observation, ownership and refusal coverage.
This is a deterministic call-count contract, not measured latency/token/quality.

`list` returns owner-scoped identity/state summaries, not full prompts, results,
previews, accounting or completion packets. Local dispatches map to one bulk
native snapshot; discovery never makes per-dispatch status calls or refreshes
settled history. Summaries retain parent/run/continuation mapping and a short
`title` (legacy prompts supply at most 100 characters).
`freshness: "native_snapshot"` names local runtime observation; remote rows use
`freshness: "recorded_observation", stale: true`, including recorded terminal
outcomes. Remote status/result/await/cancel observations are recorded separately
in `orchestration_observations`, bound to the exact admitted receipt and dispatch.
Discovery uses these durable source facts without replacing original receipts;
a continuation changes the source receipt and invalidates predecessor observations.
Completion supervision uses the same status control path. Regressive or mismatched
attempt/session observations refuse rather than reopening settled/unknown tasks.
Named discovery errors are bounded to 256 bytes, never decoded raw packets.
Explicit `status`, `result`, `session` and `events` retain detailed
access and ownership checks. Runtime errors remain visible.

`POST /subagents` with `{ "action": "lookup_session", "conversation_id": "..." }`
returns `{ "found": true, "task": <summary> }` or `{ "found": false }`.
An empty id refuses with `conversation_id_required`. Ownership comes only from
server context; foreign sessions look absent. Native lookup selects the latest
continuation chain tail, including queued continuations. The coordinator maps
its dispatch id into `task.subagent_id`, retaining the actual native id in
`remote_subagent_id`, `task_id` and `attempt_id`. Remote dispatch lookup is cached,
not inference or a remote probe; explicit control refreshes its observation.
Verified peer routing allows this same owner-scoped action. No global task array
is returned by lookup; chat watch loops should use it instead of global discovery.

## Health

`crate::subagents::health()` returns one strict shape inside `/health`'s top-level
`subagents` object:

```json
{ "queued": 0, "running": 0, "active": 0, "paused": 0, "tasks": [],
  "settled": {"completed":0,"failed":0,"cancelled":0,"unknown":0},
  "recovery_error": null }
```

`active` is `queued + running`. `queued` counts admitted children waiting for an
execution slot; paused children hold no slot. A running child with a
pending cancellation whose execution has not stopped is still
active. `recovery_error` is non-null when a durable record could not be read; in
that state new admission is refused (a lost record also lost the idempotency key
that prevents a replay). No prompts, transcripts or credentials are included.

### Live execution snapshot

Native `status`, discovery and `subagents.tasks[]` expose `execution` only for a
running task (otherwise null). It belongs to the named **task and dispatch**, not
just the session. `generation` changes on resume, even within the same boot and
millisecond. A session-row fallback cannot report these process-local samples:
`last_progress_at` on that row remains a lifecycle/lease stamp, not evidence of
model output. Do not compare clocks or carry samples between generations.

- `step` is the agent round (0 before the first). `elapsed_ms` starts at dispatch;
  `phase_ms` is time in `unknown`, `agent`, `provider`, `stream`, `backoff`, `tool`
  or `wait`. `phase_samples_ms` retains at most 32 completed `[phase, duration_ms]`
  pairs, oldest first. No prompts, arguments, tool names, IDs or errors in samples.
- `heartbeat_expected` is true in agent code. `heartbeat_age_ms` measures silence
  since any captured event. `progress_age_ms` measures time since meaningful work
  (from dispatch if none). `last_progress_elapsed_ms` and `last_progress_kind`
  are null until a nonblank model fragment, completed reply or successful tool
  result (`fragment`, `reply`, `tool`). Fresh argument fragments count beyond
  the UI preview cap. Preview updates, keepalives, reconnect notices, backoffs,
  explicit awaits (even if they return a settled task), deferred results, failures
  and cancellations do not advance that clock. Progress describes execution,
  not a guarantee the work will be committed or the task will succeed.
- `deadline_elapsed_ms` is the observed phase horizon on the same monotonic clock
  or null if unspecified. It is **not** a worker timeout. `attempts` counts provider
  boundaries including summaries and observed reconnects (not a missing gateway
  or its opaque internal requests); `retry_count` counts
  announced retries. The existing sampler supplies `health`, `consecutive_stalls`,
  `cause` and `episode` ([calibration](CHILD-STALLS.md)). Reading status neither
  samples again nor schedules work. A wait or provider deadline does not change
  the child's lifetime; no deadline is added to an unlimited worker. Observation
  does not enable alerts or poll a model.
