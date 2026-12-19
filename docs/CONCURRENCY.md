# Concurrent runs: the implementation

## Run archive inspection

Run output has two read modes. `POST /run-events` normally starts after the latest
transcript checkpoint for reconnect without duplicate rendering. Explicit
`archive:true` reads the original durable events from the supplied `after` cursor,
including output before checkpoints. The Engine's **Inspect run** uses this mode
and exposes subsequent pages. This matters when a provider emits text and then
fails: the transcript may checkpoint the error without saving that streamed text.
The archive preserves it without treating it as a successful result. Authorization
and pagination are identical; in-memory-only runs cannot claim a full archive.

## Shared resources

Participating agent runs hold an exclusive `session:<id>` claim across the run.
Lua acquires `client:local` before client, client-shell or client-bound spell tools and keeps
it until the run settles, so multi-step client interactions cannot interleave.
**`client{action:"status"}` does not claim it**: it is answered while a claim is held
or uncertain, because asking the client what it is doing is how a refusal is diagnosed
and how an uncertain effect is inspected. The other actions keep the claim even when
they only look - the client writes one screenshot file per client process and `frame`
keeps a diff cache, so both are stateful. Approved child
profiles may also declare `resources.exclusive: ["name", ...]`; these
`shared:<name>` claims are acquired together before inference. Contention fails
visibly; this is cooperative exclusion, not a waiting scheduler.

The store is shared by processes using the same runtime home, even when their
transcript databases differ. Claims survive process death. Failed or uncertain
client effects retain ownership after settlement. Uncertainty is recorded for
**unknown effects, not for refusals**: a result the node marks `effect:"none"` never
reached the client, so it leaves the run's claims settled. The node marks a refusal it
makes before dispatching (`client_not_connected`), and Lua marks the argument refusals
it makes before dispatching (`command_required`), the same way. Without that, one call
made while the window was closed - or one `shell` call with no command - took the
client away from its own run for the rest of the run, which is availability lost for a
mistake that changed nothing.

An uncertain claim no longer wedges the run that owns it. The owner - same run, same
principal, same *process* that granted the claim - may clear its own uncertainty through
the host's `recover` action (Lua: `resources.recover`), stating the evidence it
inspected. The client path calls it itself before refusing, and its evidence is the
client's own answer to a claim-free `status`: a disconnected or still-busy client is a
real answer, and it refuses rather than guessing. `recover` is deliberately **not** a
`resource` tool action: a model may not clear its own uncertainty without an
observation to show for it, so the one route to it carries evidence by construction.
Recovery is **not** a release: it
clears one flag on a claim that stays owned, durable and visible, and the action whose
answer was lost is never replayed - only a new request proceeds. A different owner, a different process, or a crashed owner still needs the operator's `resource` tool,
which requires the exact owner/run and inspected evidence. Both paths land in the same
audit history, as `recover` and `reconcile` rows.

Scope and risk: arbitrary operator shell, direct manual client calls, external
programs and separate runtime homes do not participate. A validated spell whose
steps are only node `run`/`wait` and whose checks are all node `run` does not claim
the client. A mixed spell, invalid spell or browser assertion still conservatively
claims it; a target label alone cannot bypass ownership. A failed client
call may retain a claim despite having made no effect; that costs availability
but avoids silently allowing conflicting work. Lease files and the audit history
are retained; no automatic retention/reaper is introduced. SQLite FULL synchronous
writes add latency; no throughput improvement is claimed.

Proof: `scripts/test-resource-claims.cjs` uses two real processes, kills the owner,
and tests contention, live-owner refusal, explicit reconciliation, session recovery,
uncertain-effect retention, guest denial, a claim-free `status` read, a run recovering
its own uncertain claim only after the client answers, a pre-effect refusal leaving
no uncertainty, and node-only versus mixed/composed spell locking, with a mock client
(47 checks, no skips).
Rust tests additionally verify all-or-none multi-key acquisition, identity checks, and
that only the live owning process clears its own uncertainty, with evidence, without
releasing the claim.

The canonical execution concepts and the target contract are in
[ARCHITECTURE.md section 6](../ARCHITECTURE.md#6-naming-and-execution-ownership) and
[EXECUTION.md](EXECUTION.md). This file is only the **mechanism** behind the admission,
lane, cancellation and per-run-output clauses, so a reader can find the code and a
reviewer can see what is not yet covered. Read EXECUTION.md for the contract; read this for
where it lives.

Mechanism: `rust/wa-host/src/serve/scheduler.rs`, the admission block in
`rust/wa-capabilities/src/serve.rs`, `wa_admission`/`wa_identity`/`wa_verify_peer` in
`lua/core/server.lua`, and the runtime's `subagents` module.
Proof: that module's unit tests, `scripts/test-run-isolation.sh` (hermetic, local
marker-echoing provider) and the UI check in `scripts/test-ui.ps1`.

## Identity and conversation, resolved before admission

`X-WA-Session` is an authenticated **credential**; the chat body's `thread` is the
**conversation**. They are separate, and the conversation is never taken from the header.

One **resolver thread** owns the identity interpreter. Parsed `/chat`, `/node/chat`,
`POST /runs` and `POST /run-events` requests enter a separate **admission dispatcher**;
the listener continues accepting unrelated reads and static requests during resolution.
The dispatcher has one active request and a bounded FIFO
(`WASM_AGENT_ADMISSION_QUEUE_DEPTH`, default 4, range 1..256). Overflow or an unavailable
dispatcher returns `503 admission_busy`. Queue residence and resolver waiting share
one deadline (`WASM_AGENT_ADMISSION_TIMEOUT_MS`, default 8000 ms), after HTTP parsing.
Expired queued requests return `503 admission_timeout` without being resolved or admitted.
An already executing Lua resolver is not interrupted by the deadline; its caller times
out and its result cannot admit a run. Subsequent identity-dependent requests can still
time out behind that resolver. Cancellation authenticates through this same bounded
queue; it bypasses model node-threads, but has no separate authentication capacity.
The resolver calls `wa_admission(session, node, body)` before any node-thread is reserved and
returns the authenticated user and the real conversation id, or an error:

- a nonempty invalid/expired credential is refused `401 invalid_session` - it never reaches a
  run as the default master (`lua/core/users.lua`'s strict `users.resolve`);
- a named thread owned by another user is refused `403 forbidden_thread` before a slot is
  taken;
- a body with no thread returns the session `agent_for` would resume (created if needed), so
  the scheduler owns a real id instead of an empty key.

This matches [EXECUTION.md](EXECUTION.md#seven-concepts-seven-different-identities).

## Responsiveness under background work

`choose_node_thread` excludes busy node-threads and slots claimed by the scheduler when
routing reads. A claim matters before a run starts, while its busy label is still empty.
The scheduler snapshot is taken before the pool lock to preserve the admission lock
order. Reads still use run slots below `control_floor`, and writes still use slot 0.
Pool growth and bounded overload behavior retain their existing limits.

Risk: node-thread labels and scheduler snapshots are observations, not an atomic reservation
for each read. This change avoids a known busy or claimed node-thread when idle capacity is
available; it does not guarantee a read latency bound under total saturation or a race
with new work. HTTP parsing, interpreter creation, journal/SQLite writes and socket writes
can still delay the listener. Ordinary requests may now pass a request awaiting identity;
run ownership and per-conversation admission order remain enforced by the scheduler.

Run the standalone scratch tier with a freshly built binary:

```
node scripts/test-bg-responsiveness.cjs <wa-binary> --compiled-serve-sha256 <build-time-serve.rs-sha256> --report <report.json>
```

`--expect-reproduction` verifies the original failure against a baseline binary.
The script uses random scratch ports, a private database/home, deterministic Lua
barriers, a local mock provider and exact child PID cleanup. It exercises the real Rust
listener/scheduler/provider host with minimal Lua handlers; it does not exercise the
full application or a paid provider. The compiled-source hash is caller-attested.
No capacity stress is directed at a live node, and this test does not add gate time in
`test.sh` pending the factory's measured tier decision.

Baseline at `ab827c88`: three fresh ARM64 Linux scratch runs reproduced both causes in
1.38..1.47 seconds per run. Some reads waited 610..612 ms for background node-thread 2 while
other read node-threads answered in 3..7 ms; their interpreter identities attributed the
delay to routing. A separate held resolver, with no admitted run, delayed health,
page and Lua reads by 610..611 ms. The 600 ms barrier intentionally sets the observed
delay; these small controlled samples locate bottlenecks and cannot choose production
timeouts or establish production throughput.

With the dispatcher and read selection fix, three fresh scratch verifications took
3.63..3.67 seconds including a pressure phase. Reads stayed at 1..8 ms; depth-2 queue
overflow returned `admission_busy` in 1..2 ms. The active holder and two staggered waiters
expired in 1801..1809 ms under a fixture deadline of 1800 ms. After release, expired
tokens never entered Lua or run handlers, and recovery completed without inference.
Normal verification includes this phase; `--phase pressure` selects it alone.
The 8-second watchdog starts cleanup; child-exit verification has its own 1.2-second
bound. These are controlled fixture measurements, not production latency promises.

## The admission rules

1. **One writer per conversation, from admission to completion.** A conversation is
   claimed when the run is admitted - not when it starts - and held until the last run
   queued behind it completes. A second run for the same conversation is *behind* the
   owner and cannot be handed a different node-thread.
2. **A node-thread never executes a conversation it does not own.** The claimed set is passed
   to the node-thread pick, so a node-thread reserved for a run that has not started is not offered
   to another conversation.
3. **The lanes are separate index ranges, not priorities.** Run node-threads live below the
   control floor; the control lane owns the top of the range. Background runs use only
   indices `WASM_AGENT_INTERACTIVE_RESERVE..run_capacity` (default reserve **2**), so two
   concurrent chats remain possible while background work saturates the rest. Background
   concurrency and backlog are bounded (`WASM_AGENT_BACKGROUND_MAX`, default
   `capacity - reserve`; `WASM_AGENT_BACKGROUND_BACKLOG`, default 8), and one
   conversation's own backlog is bounded (`WASM_AGENT_SESSION_QUEUE_DEPTH`, default 4).
   Overflow is an explicit 503 (`background_queue_full`, `session_queue_full`), never
   invisible loss.
4. **One admission for every run.** A local `/chat`, a directly-arriving peer `/node/chat`,
   and a relayed `/node/chat` all travel the same scheduler. The node-thread channel carries both
   HTTP and relay work, so a peer run cannot bypass admission on node-thread 0's housekeeping
   path. A peer's signature is verified **once, before admission**
   (`wa_verify_peer`), and the conversation is keyed by the verified author, never by the
   `x-wa-node` header; the run half (`wa_node_chat_verified`) does not re-verify, because a
   second check of the same signed request is refused as a replay.
5. **The class marker is one-way.** `X-WA-Run-Class: background` (case-insensitive)
   demotes a run into the background lane. Every other value, including `interactive`, is
   ignored and the run keeps the default. **No header value grants reserved capacity**, so
   an untrusted caller cannot promote itself.
6. **Idle-only maintenance is admitted before a lane.** `POST /compact` is not a run and not
   a read/control call: the listener answers `node_busy` from the scheduler's queued/running
   run states and the subagent runtime's active counts before any node-thread is chosen, so
   an active chat run cannot hide the guard behind its own queue. An idle request keeps the
   writer lane, so a run admitted later is serialized behind it rather than overlapping it.

`/health` reports `runs[]` (conversation, node-thread, lane, pending), `run_ids[]`
(conversation, run_id, state), `run_limits` (session backlog, background bounds,
interactive reserve, control node-threads) and `subagents`/`subagent_counts`, so the guarantees
are observable from outside the process. None of these carry a prompt or a credential.

## Human input crossing a background turn

A child-return/background run can own the conversation while an idle-looking page
is between health polls. UI chat payloads carry `if_idle:true`: after authentication
and conversation-owner resolution, the scheduler atomically refuses an occupied
conversation with HTTP409 `session_busy`, `not_started:true`, `effect:"none"`.
No second admission, journal run or cancellation exists on that path. This only
narrows local interactive admission; legacy API/background/peer queue policy and
single-writer ordering remain unchanged.

The UI first follows a known background owner and delivers text via the existing
idempotent steering lane. The native409 closes the health-check/POST race and
permits the same handoff only because it proves no chat was admitted. Unknown
responses never authorize replay. The page keeps draft text/files until confirmed
admission, preserves newer typing, reports non-SSE failures, and does not send
attachments through the text-only steering API. Ctrl+Enter reconciles even when
local busy state was stale. A queued cancellation acknowledgement may detach that
waiting browser socket and follow the actual owner; it never claims native
settlement or cancels/replays the older background turn.

`test-chat-handoff.cjs <built-wa> <fresh-evidence> [--embedded]` uses a real private
server, scheduler, steering database and fake model stream to prove409/no backlog,
unchanged owner, one consumed correction and subsequent idle admission. The real
browser `test-background-handoff.cjs <fresh-evidence>` plus `--post` checks visible
controls/live replay, post-preflight races, keyboard, newer drafts, files, failure
visibility and queued-cancellation view recovery. No live user input is replayed.

## Lane reservations and the serial gate

> **Release-only (29/10).** The serial gate below runs only when a human asks for a release; routine
> landing does not reserve it (focused checks plus `integrate`, see `AGENTS.md`).

The lanes above are the runtime's: node-thread index ranges, the interactive reserve, and
`WASM_AGENT_SUBAGENT_CONCURRENCY` (the default is **6**, `DEFAULT_MAX_CONCURRENT` in `rust/wa-capabilities/src/subagents.rs`; the pool clamps 1..16). The
**integration lanes** - producer, reviewer, gate, merge - are roles a *run* takes, and what each may
and may not do is stated once in `skills/git-orchestrator/SKILL.md` ("The integration protocol").
What this section owns is how many of them fit, and what is serial.

- **The target is 16-32 lanes with a few reserved**, and the reservations are the point: a delivery
  must never wait behind producers for a reviewer, a gate or the merge lane. A reservation is a slot
  (the pool total, a profile's `limits.max_children`) and, where two runs must not interleave, a named
  exclusive claim (`resources.exclusive: [...]` in an approved profile, above). No profile on this
  node declares one yet - that is a config change to make, not a rule to write.
- **A number is raised only with the measurement**: peak CPU *and* per-task wall clock, more than one
  sample per setting, on a box that is not carrying someone else's build. `docs/EVOLUTION.md` ("Gate
  parallelism") has the only pair measured so far; it settles that the knob works and that the cap is
  not free, and it settles no default. 16-32 is the owner's target, not a measured default.
- **The gate is a reserved serial resource, not a free-for-all - and since 2026-10-02 it belongs to a
  RELEASE.** A landing no longer waits for it (`--gate-mode none` is `scripts/merge-lane.mjs`'s
  default) and neither does a deploy (`WA_DEPLOY_REQUIRE_RELEASE_PROOF` unset); `scripts/wave-release.mjs`
  runs it on demand or at the end of a wave, and its receipt is the only thing `release_verified: true`
  means. One gate run per tree at a time;
  `WA_GATE_JOBS=<n>` caps `CARGO_BUILD_JOBS` and `RUST_TEST_THREADS`, and the gate prints what it ran
  with. Two uncapped gates on a 16-core box each claim the whole box - the failure that knob exists
  for - and a gate that ran beside another build is weak evidence about the tree it names: the
  measured pair already had a foreign build inside its sampling window.
- **Wide production, serial landing.** Producers and reviewers run many at a time; the merge, the
  merged tree's gate and the push to `origin/main` are one at a time per tree. Within one tree, one
  unlanded editor per hot file - `skills/git-orchestrator/SKILL.md` says which file counts as hot and
  why the hot file's change lands first. The canonical checkout's turn is enforced, not assumed:
  `scripts/landing-queue.mjs` hands one lease at a time to the landers who ask for it, in FIFO order,
  tells each one its position and the holder, refuses a dirty canonical tree that belongs to nobody
  (naming the files), reclaims a dead holder with a logged reason, and retests a branch only when the
  upstream move can change the result (`docs/LANDING-QUEUE.md`). Measured 2026-11-10: six interleaved
  landings cost one session ~20 minutes of rebase-plus-fast-path rounds, two of them for docs-only
  moves.

The reservation above is now enforced by a queue rather than by convention: `scripts/gate-lane.mjs` is a
durable, node-wide admission lane for the CPU-heavy commands the serial resource runs. It decides *when*,
never *what*: the command is the caller's; `scripts/test.sh` retains complete coverage - the gate is still
the gate - and a skip count is still read out of the gate's own verdict line rather than counted by the
lane. One state directory per node (`<home>/.wasm-agent/gate-lane`, `WA_GATE_LANE_DIR` to move it) holds
one durable row per request: who asked, what it will run and where, which slot it is behind, how long
that slot has been held, its depth in the queue, and - when it ends - why. `status` answers "who holds
the gate" from those rows and `history` keeps every transition. `WA_GATE_LANE_CAPACITY` is how many gates
fit at once, and its default is **1**. Two entry points, because the runner differs: `run` spawns the
command and is the only supervisor, while `acquire` grants the slot to a caller that already owns the
gate process - `skills/parallel-evolution/scripts/finish.mjs`, or `scripts/merge-lane.mjs` in its
disposable clone - blocks while it holds it, spawns nothing, and leaves `release --id <n>` to end the
claim. Liveness is this repository's own primitive from `rust/wa-capabilities/src/resources.rs`: an exclusive
SQLite lease the OS releases on death, never a PID timeout. A holder that dies is `abandoned` and its
slot frees; a holder whose *gate* survives it is `orphaned` and the slot stays held, because a gate still
burning cores is exactly what must not run twice. A dead claim is reconcilable from the record's own
evidence (`reconcile --id <n> --evidence <text>`), and a request that cannot be satisfied ends `refused` -
terminal, named with the holder, its elapsed time and the depth it gave up at, never re-dispatched. That
last clause is the one that matters: a non-terminal refusal that came back every tick once created ~1322
worktrees on this machine.

Both consumers take a slot around the gate they run. Missing scripts, unreadable stores and
version skew refuse execution; no passing proof is manufactured. `WA_GATE_LANE=off` is the
explicit named escape hatch and is never selected automatically. Reached/refused is terminal:
`finish.mjs` reports `gate_verified:false`, and the merge lane exits 6 with `gate_refused`.
Inheritance requires both `GATE_LANE_HELD` and `GATE_LANE_ORIGIN` naming a live ancestor-owned
lease, validated by the reservation owner. A copied sibling marker is not admission. Timeout
is not descendant drain: the source finisher and merge consumer retain uncertain acquisitions
for explicit reconciliation. `gate_ms` excludes queue wait; `gate_lane.waited_ms` records it.

Within the admitted complete gate, `WA_CHECK_JOBS=1..4` bounds independent JS fixture width
(default 1). The discoverable `gate-check.mjs list` describes commands, isolation, CPU/memory
estimates and exclusive resources; each fixture has private runtime/config paths and output.
Declared memory sums bound admission, not process RSS. Unknown/shared inline/runtime checks
remain serial. Focused producer proof never replaces complete verification of the combined
candidate. Exact-tree full evidence can be reused with its log hash, actual exit and skip count;
changed source requires execution. Bootstrap, entry points, measurements and limits are in
[RECOVERY-THROUGHPUT.md](RECOVERY-THROUGHPUT.md).

## The lane boundary and the repository's own lane policy

A lane **ends** when the repository can say so deterministically, and the answer is one command:
`skills/git-orchestrator/scripts/audit.mjs verify <repo> origin/main` exits 0 only when every in-scope tip
is integrated into the target, origin carries only `main`, and `origin/main` **is** that target. That
detection runs at a wave's two boundaries and is implemented once
(`scripts/lib/lane-boundary.mjs`): a landing's exit and the next wave's entry, wired into the entrypoints
that already exist (`scripts/wave-lifecycle.mjs`: `create` is the next wave's entry, the completion check
is the landing's exit). A refusal is by name - `lane_boundary_enter_refused:`, `lane_boundary_exit_refused:`,
`lane_boundary_detector:integration_incomplete` - and the module re-derives no git check of its own: it runs
the declared command and parses the audit's own JSON.

What a repository must reach to be ended is **the repository's declaration**, in `lane-policy.json` at its
root: `contract`, `end_state.statement`, `gate.on = release`, `deploy.when`, and `checks.enter` /
`checks.exit`. Each declared check is an argv array (no shell interpolation) and each phase must declare
the detector, so "the same detector at both ends" is a property of the run and not a sentence in a file.
**An absent file adds no requirement**: the boundary returns `policy_present:false`, runs nothing, and
refuses nothing - fixtures, other projects and one-off lanes stay free, and that is a measured property
(`scripts/test-lane-boundary.mjs`). A malformed file is a refusal, not an assumption, because a boundary
that cannot be read must look like neither a pass nor a silence.

This repository's own declaration is `lane-policy.json`, and it also declares `remote.main_only: true`.
The push side reads that declaration: `.githooks/pre-push` refuses to publish any ref other than
`refs/heads/main` on the integration remote, allows `main` and ref deletions (which move toward the end
state), and allows everything when the file is absent or says `main_only: false`. Like the commit guard it
is **convenience, not a boundary**: `--no-verify`, `-c core.hooksPath=<empty>` and a checkout whose
`core.hooksPath` is elsewhere all publish the branch for real, each measured in
`scripts/test-push-guard.sh`. The enforcement point that cannot be skipped stays remote-side (branch
protection on `origin/main`, or a `pre-receive` check) and naming it is the owner's decision.

**A hook that is not executable is not a hook.** Git consults `<hooksPath>/pre-push` only when it carries
the executable bit (`git githooks(5)`), and the index mode is what a clone materialises - so all three
hooks must be committed `100755`. The first version of this guard was committed `100644` while its siblings
were `100755`; on this Windows node MSYS synthesises the bit from the shebang, so running the hook here
proved nothing, and the defect was invisible until the reviewer read the index. `scripts/test-push-guard.sh`
now asserts the mode and reaches the hook through the repository's own `core.hooksPath` (a plain
`git push`), not through a per-command override that selects the hook by hand.

### Recorded residues of this boundary

- **The bootstrap exemption is one-sided, deliberately.** `wave-lifecycle.mjs` `create()` records the entry
  boundary's verdict instead of being refused by it when `manifest.bootstrap === true` - a bootstrap exists
  for a repository whose baseline is already dirty, which is exactly the state `checks.exit` refuses. The
  completion check has no such exemption. A reviewer could not construct a reachable case for the
  asymmetry (`verify()` and `gitBaseline` refuse a dirty or non-main-only baseline first), so it is recorded
  here and asserted as a property in `scripts/test-lane-boundary.mjs` rather than "fixed" into a path that
  would break bootstrap recovery.
- **A refusal carries the failing check's own words.** `lane_boundary_check_failed:<phase>:<argv>` names the
  check; `lane_boundary_check_stderr:<first 400 characters>` says why, because a blocked wave keeps the
  reason built from those tokens. Before this, a declared check that could not resolve its own script left a
  reviewer reading `lane_boundary_detector_report_unparseable` where the cause was `Cannot find module`.

## Cancellation

`POST /runs {action:"status"|"cancel", thread|conversation:"<id>", run_id?}` is answered on
the admission dispatcher from the scheduler's own state, so it never queues behind the
run it is cancelling. It shares the bounded identity queue and deadline described above.
Identity comes from `wa_identity`; an invalid credential is `401`, and a run
owned by another user is `403` (with a run id) or `404` (without). A run has its **own**
cancel flag, so cancelling a running run does not cancel the run queued behind it.

`cancel` sets the flag and reports the state the run was in; it never claims the run
stopped. The run's state becomes `cancelled` only when it settles, and a queued run that was
cancelled before it started settles its own stream exactly once and never executes.

The node-thread installs the run's flag as a thread-local current-run context, and
`serve::run_cancel_requested()` is registered with the runtime as the run half of unified
cancellation (`host::set_run_cancel_probe`). The runtime's provider reader and agent loop
poll `host::run_cancel_requested()`, which combines the run flag with a child task's own
flag. The UI's Stop sends this request before aborting the stream, so stopping a run stops
it on the node rather than only in the page.

## Bounds: every queue, buffer, cache and retry loop

One table, because the failure these all share is the same one: something grows while nobody is
reading it. The columns are the four questions worth asking of any of them - what is the bound,
what happens at it, can an operator see it, and what does a cancel do to it. `drop-oldest`,
`refuse` and `close` are the only honest answers; "nothing" is the defect.

| Where | Bound | At the bound | Visible in | On cancel |
| --- | --- | --- | --- | --- |
| HTTP listener -> admission dispatcher (`serve.rs`) | `WASM_AGENT_ADMISSION_QUEUE_DEPTH`, default 4 (1..256) | `503 admission_busy` | the answer itself; `/health queue` counts admitted work | the request was never admitted |
| Identity resolver requests (`serve.rs`) | `sync_channel(4)` | `503 admission_busy` | the answer itself | - |
| Read/control admission (`serve.rs`) | `WASM_AGENT_READ_QUEUE_DEPTH`, default 16 (1..256) | `503 read_capacity_busy` | `/health read_admission` (`waiting`, `queue_depth`, `timeout_ms`) | - |
| Node-thread work queue (`serve.rs`) | `WASM_AGENT_QUEUE_DEPTH`, default 256 | `503 node_busy`, the run completed | `/health queued` | the work item carries the run's own flag |
| Relayed peer runs -> node thread | the same node-thread queue | `503 node_busy` to the peer, run completed | journal + peer answer | the relayed run's own flag |
| One conversation's run backlog (`scheduler.rs`) | `WASM_AGENT_SESSION_QUEUE_DEPTH`, default 4 | `503 session_queue_full` | `/health run_limits.session_queue_depth` | a queued run cancelled before start settles once and never executes |
| Background lane (`scheduler.rs`) | `WASM_AGENT_BACKGROUND_MAX`, `WASM_AGENT_BACKGROUND_BACKLOG` default 8 | `503 background_queue_full` | `/health run_limits` | as above |
| Subagent execution (`subagents.rs`) | `WASM_AGENT_SUBAGENT_CONCURRENCY`, default 6, clamp 1..16 | a queued child waits; `capacity` is a condvar, not a busy loop | `/health subagents`, `subagent_counts` | a child cancelled before it starts settles `cancelled_before_start` |
| Subagent HTTP await (`subagents.rs`) | `WASM_AGENT_SUBAGENT_AWAIT_MS`, default 10000 | the wait returns the child's state | child record | interrupts the *wait*; the child keeps its own rules |
| Client bridge commands (`client_bridge.rs`) | `MAX_QUEUED` = 16 | `client_queue_full`, counted | `client{action:'status'}` `.queued` / `.queue_refused` | withdrawn if no client took it (`effect:"none"`), else `effect:"unknown"` with the id |
| Client bridge results (`client_bridge.rs`) | `KEEP_RESULTS` = 8 | oldest dropped | `.results_kept` | - |
| Client bridge connections (`client_bridge.rs`) | `MAX_CONNECTIONS` = 32 | `503 too_many_connections` | `.bridge.connections` | - |
| Client bridge request (`client_bridge.rs`) | `MAX_REQUEST` = 32 MiB | `413 request_too_large` | - | - |
| Component websocket inbound frames (`service_io.rs`) | `WS_INBOUND_FRAMES` = 256 and `WS_INBOUND_BYTES` = 16 MiB | **close** the socket (a dropped frame corrupts the protocol); counted | `/health component_io.ws_bound_closes`, `WsConn::over_bound()`, one stderr line | dropping the connection stops the pump |
| Component websocket outbound frames (`service_io.rs`) | `WS_OUTBOUND_FRAMES` = 64 | `CLOSED` to the guest, socket closed, counted | `/health component_io.ws_bound_closes` | - |
| One websocket frame / one service HTTP body (`service_io.rs`) | `MAX_MESSAGE` 32 MiB / `MAX_HTTP_BODY` 96 MiB | the frame closes the socket; the body read is limited | stderr line / error | - |
| `wa:bus` per-subscription buffer (`wa-bus`) | `SubscribeOptions.capacity`, default 64 | `OverflowPolicy::DropOldest` (or `DropNewest`), counted | `Delivery::dropped`, `Subscription::dropped` | the stream drop unsubscribes and stops the pump |
| `wa:bus` -> guest stream channel (`bus_host.rs`) | the subscription's capacity | drop oldest, counted by the bus | subscription counters | component stop revokes the subscription and the pump exits |
| `wa:queue` (`wa-queue`) | `Policy::max_inflight`, per-lease-holder lease | `TakeOutcome::AtLimit {leased}` (`lease_lost`, `empty`) | queue metrics, `/health` | a leased job returns on lease expiry, counted `lease_expired` |
| STT job leases (`stt_node.rs`, `wa-stt-remote`) | `lease_ms` + heartbeat | the queue recovers a lapsed lease | `lease_recovered`, `stt` health | **not released early**: a cancelled decode keeps its lease until expiry (below) |
| STT settled receipts (`stt_node.rs`) | `RECENT_KEPT` = 32 | oldest dropped | `/health stt.recent` | - |
| STT tunnel calls (`stt_node.rs`) | one tunnel thread, one job at a time | that thread is the only producer of calls | tunnel counters | the tunnel thread is the node's, not the run's |
| Operation output (`wa-operation`) | `output_limit`, default 8 MiB (max 64 MiB) | truncated, `output_limit_exceeded`, head+tail kept | `state.output_truncated`, `stdout_path` | the run's cancel cancels the operation and waits up to 1 s for settlement |
| Operation index / history (`wa-operation`) | SQLite rows, cursor reads (`VIEW_BYTES` pages) | pagination | `next_offset` | - |
| Telemetry sink buffer (`wa-telemetry-sink`) | `Bounds`: 4096 records, 4 MiB, 64 KiB per record | drop-oldest, a larger record is refused | `telemetry_dropped` | - |
| Telemetry trace ring / span attrs (`wa-telemetry`) | fixed-size rollup buckets, `max_span_attrs` | oldest bucket / attribute dropped | rollups | - |
| Governance audit rings (`wa-governance`) | `REFUSAL_RING` 32, `MEMORY_AUDIT_RECORDS` 512 | oldest dropped | policy audit | - |
| Component CPU/memory (`wa-governance`) | `memory_mb` default 512 (16..4096), `cpu_ms` default 5000 (10..60000) | the epoch is parked, the call refused | component metrics | - |
| Pending served control (`lua/core/server.lua`) | `CONTROL_MAX` = 64 and a 600 s TTL, swept on **insert** | oldest pending session dropped | `wa_control_pending_count()` | a cancelled run's `/bind` never had one |
| Provider stream-cut retries (`lua/core/agent.lua`) | `provider.stream_cut_retries`, default 3 (`=0` fails fast) | the run fails as `provider_incomplete_stream` | telemetry span, transcript row | a cancel stops before the next attempt |
| Telemetry write retries (`lua/core/telemetry.lua`) | `WASM_AGENT_TELEMETRY_WRITE_ATTEMPTS` 2 (1..20), 8 s budget, cooldown | the write is dropped and logged | `telemetry.drops()`, `dropped_writes` on the run report | - |
| Relay send retries (`lua/core/nodes.lua`) | 3 attempts, 60 s overall deadline | the last refusal is returned | hook events, peer answer | the caller's own budget |
| Subagent continuation retries (`lua/core/subagents.lua`) | 3 attempts on `session_tail_changed` | the last error is returned | child receipt | - |
| Backup retries (`lua/core/backup.lua`) | `WA_BACKUP_ATTEMPTS` 3, linear backoff | the refusal is reported, the store is left alone | diagnostics | - |
| Self-wake registrations (`lua/core/selfloop.lua`) | 16 `wake_on` entries, 16 probe calls, durable `pending` rows | `wake_on_too_many` / `probe_call_limit` | footer, `wake status` | `wake cancel <id>` is a stated transition, never a replay |

What this table deliberately does **not** claim: that every bound is the right one. The numbers are
the ones the code enforces today, with the knob that moves each. A row whose knob has no measurement
behind it is a default someone chose; changing it is a separate, measured decision.

### How far a cancel actually reaches

The chain is one flag per run (`AtomicBool` in the scheduler) plus one per child task, and the answer
at every step is `host::run_cancel_requested()`:

- **into the provider read and the agent loop**: polled between chunks; the cancel path also shuts the
  registered socket down, which is what wakes a read that has nothing to read. A foreground run whose
  provider has sent nothing stops on the next chunk or at the read timeout, not the instant the flag
  is set (recorded below, unchanged).
- **into a tool call's host work**: `bash`/`operation`, `http`, `http_sse`, `stream_completion`, the
  QuickJS interrupt and codemode all poll it; an operation is cancelled and the caller stays attached
  until it settles, so an effect cannot outlive the run that owns it.
- **into the client bridge**: added with this inventory. A waiting caller now checks the flag every
  100 ms instead of sleeping the whole budget, and a command no client has taken is **withdrawn** -
  before, a cancelled run's `client` call stayed queued and a client that reconnected later would
  execute it for a run that no longer existed.
- **into streams**: the SSE reader checks per line; the per-run sink is thread-local and is dropped
  with the call, so a cancelled run cannot write into the next run's socket.
- **not into a spawned subagent**: by design (`subagents.rs`): an interrupted await says so and names
  the child, and the child keeps its own cancellation, idempotency and settlement rules. That is a
  recorded decision, not an oversight - this file states it in "What this does not cover".
- **not into a leased STT job, and not into a relay/mesh call in flight**: both are independent of the
  run that asked for them and are bounded by their own deadline or lease instead. The next section
  names both as gaps rather than pretending the flag reaches them.

### Gaps recorded here, deliberately not fixed

- **A cancelled STT decode keeps its lease** until `lease_ms` expires, so the audio can still be
  decoded for a run that is gone. Fixing it means a queue-side `release` the `wa-queue` policy does
  not have yet (`take`/`settle` are on the lease holder's side), so it is a change to the queue contract, not to the
  caller.
- **A relay or mesh call in flight is not aborted** when the calling run is cancelled: it finishes or
  times out inside its own budget. It writes nothing into the run (its answer is dropped), so the
  cost is time, not an effect.
- **The STT tunnel's `pending`/`waiting` maps have no cap.** They are produced by one tunnel thread
  that handles one job at a time, so the number of outstanding signed calls is bounded by that
  thread's behaviour rather than by a constant; a second tunnel thread would need the cap.

## The per-run output sink

`host.stream` is a host function, so `write_event` cannot take a run id through its
signature without changing `host.rs`; the signature is deliberately unchanged. The sink is
**thread-local**: the SSE handler installs the run's socket for the length of the Lua call
and restores the previous sink on drop; a relayed run installs a buffer local to that call.
There is deliberately no process-wide fallback.

When a browser reloads during a local SSE run, the old socket cannot be transferred to the new page. The node
keeps the active run's unsaved event tail in memory and serves it through owner-scoped `POST /run-events`.
`record_turn` emits a checkpoint after each durable message; events before it are already represented by the
transcript, so the refreshed page reloads through that message and then applies only the newer events. Tool-call
ids let the page attach a replayed live call to its already-painted pending row, and message ids prevent a saved
final reply from appearing twice. File-backed servers persist admissions and emitted events in `<database>.run-journal.sqlite`.
Run IDs remain unique across restarts. Events are committed before socket delivery; `/run-events`
returns owner-scoped pages of up to 512 events after the latest transcript checkpoint. `next_seq`
is the delivered cursor and `has_more` indicates another page. Evidence remains available after
settlement and restart. In-memory test databases retain the earlier 4 MiB transient replay behavior.

A separate `<database>.run-lease.sqlite` holds an exclusive SQLite lock for the server lifetime.
A second server using that database refuses startup; OS lock release after process death permits
recovery. On restart, queued admissions become `not_started`, and executing admissions become
`unknown`. Neither is automatically executed. `POST /runs {action:"inspect",thread,run_id}` returns
the original request and recovery guidance to its owner, including requests that never reached the
transcript. The recovery policy stays in Lua: inspect transcript/operations/effects before deciding
whether a new continuation is safe. `completed` means execution settled, not verified task success;
an emitted error settles as `failed`. Cancellation remains a request until settlement.

Risk: full stream evidence increases disk writes and storage. SQLite uses FULL synchronous commits;
this favors recovery correctness over unmeasured throughput. There is no automatic evidence pruning
in this slice. Back up both the transcript and run journal. This is a server ownership lease, not an
OS sandbox or a claim that independently launched CLI writers are serialized by the HTTP scheduler.
The process-kill fixture `scripts/test-run-recovery.cjs` proves restart, no automatic replay, original
queued request preservation, stable IDs/cursors, ownership denial and duplicate-server refusal with
real processes and mock inference.

### Interrupted runs are re-driven, never replayed (29/10)

Measured 29/10, session 2f458650, 16:10:53Z: the provider (deepseek-v4.1-flash via opencode-go) cut a
stream 72 bytes into a visible reply and the run died with `provider_incomplete_stream`: that case
had only the opt-in retry budget (0). Two recoveries now share one rule: re-drive the model turn from
the recorded transcript with a notice, never re-execute a recorded or partial tool call.

- **In run** (`agent.lua`, `provider.stream_cut_retries`, default 3, `WASM_AGENT_PROVIDER_STREAM_CUT_RETRIES=0`
  restores fail-fast): the partial reply is kept as an `ok=0` row, handed back to the model with a
  harness notice ("cut off ... not executed ... continue"), and the step is asked again after 1/2/4 s.
- **On CLI start** (`run_recovery.lua`, `chat.lua`): a continued thread whose tail is `unfinished`
  (the process died mid-run) or `failed` by a transport cause is re-driven once with an
  `[Automatic recovery]` prompt; `note_interruption` adds its notice. The session claim
  (`resources.begin`) refuses while the owning process lives. One attempt per interruption, tails
  younger than 6 h (`WASM_AGENT_AUTO_RECOVER_MAX_AGE_SECONDS`), off with `WASM_AGENT_AUTO_RECOVER=0`.
  Not covered yet: a node-served run left `unknown` by a node restart still waits for `inspect`.

Proof: `scripts/test-stream-cut-recovery.lua`.

## Subagents are a control call

`POST /subagents` calls the runtime's global `wa_subagents(body, session)`. It is served by
the **control lane**, never a run slot, and is never admitted as a run: `start` launches a
native background child, so the route itself is a control call. An invalid credential is
refused `401` at the boundary. The HTTP `await` is capped
(`WASM_AGENT_SUBAGENT_AWAIT_MS`, default 10000) so one control slot cannot be held
indefinitely; `POST /runs`, `POST /run-events` and `/health` are answered without a node-thread,
so cancellation, live replay and health stay prompt even while every control slot is awaiting.

## What this does not cover

Stated so a verdict is not read for more than it says:

- **A foreground run's silent provider read is not socket-interruptible.** Cancellation is
  observed between provider chunks, and the runtime's socket shutdown is wired for child
  tasks. A foreground run blocked on a provider that has sent nothing is stopped when the
  next chunk arrives or the read times out, not the instant the flag is set.
- **The sentinel does not set `X-WA-Run-Class`.** A wake takes the default (interactive);
  the sentinel already limits wake concurrency and refuses to wake while a person's turn is
  running, so the reserve is not unprotected.
- **A slow write still occupies node-thread 0.** Writes remain pinned to node-thread 0 for the
  one-writer guarantee; the two interactive slots mean an operator's *run* is not stuck
  behind it, but an operator's next *write* can be.

## Peer-run proof

`scripts/test-peer-run-admission.cjs` proves the authorized peer path end to end with two isolated
nodes, a local rendezvous/relay and a local mock model - no cloud rendezvous, no paid account:

    node scripts/test-peer-run-admission.cjs [wa-binary]

It runs a signed direct `POST /node/chat`, a signed relayed one, and one through the native Lua sender
(`nodeslib.remote_chat`), and asserts against the node's own `/health` that the run went *through
admission*: the verified peer author owns the conversation, the authenticated body `thread` is the
scheduling key, the peer run is `background` on a background node-thread (not one of the two interactive
slots), a duplicate signed request is `replayed_request`, a body that does not match its signature and
an unregistered master are refused before admission (no owner is created), a registered guest is
`forbidden_role`, and the peer's transcript is not in the destination operator's session list. A
successful reply is itself the proof that the signature was verified exactly once: the run half does
not re-verify, because a second verification of the same signed request would be refused as a replay.

### The signed target binds the request

A `/node/chat` body is an envelope whose `to_node_id` is inside the signed bytes:

    {"to_node_id":"<target node id>","text":"<prompt>","thread":"<optional conversation>"}

The signature domain is **`chat-v2`**: `chat-v2|<from>|<ts>|<sha256(body)>`. The version is part of
the signed message, so the target, the prompt and the thread are all authenticated *and* a new request
cannot execute on an old receiver. The receiver checks `to_node_id` against its own node id at
admission, before any conversation, node-thread or model call. This is what stops a relay (or anyone on the
path) from redirecting a valid chat: the relay envelope's outer `to`/`path` are not covered by the
transport signature, but a chat signed for node A delivered to node B is refused `wrong_target`, a
changed path is refused because the signature names the `chat-v2` kind, and a changed body is refused
`bad_signature`. The fixture proves this with two real destination nodes that both trust the same
peer: A and B are both valid recipients, so only the signed target tells them apart.

### Compatibility and migration

**Both directions fail closed until both ends are upgraded, and nothing ever runs the body as text.**

The signature domain changed from `chat` to `chat-v2`:

- a new sender -> a new receiver works (the target-bound envelope, verified as `chat-v2`);
- a legacy sender -> a new receiver: the legacy `chat|...` signature does not verify as `chat-v2`, so
the receiver refuses `legacy_peer_protocol` (direct: 400; relay: 403) and the request never reaches a
model. This holds even when the body carries the new target fields;
- a new sender -> a legacy receiver: the legacy verifier reconstructs `chat|...` and the signature is
`chat-v2|...`, so it refuses `bad_signature` before any model. A new request cannot execute on an old
receiver, even if a malicious relay redirects it.

The version is deliberately breaking: there is no capability negotiation and no insecure fallback.
Upgrade both ends together. The fixture proves both directions with a faithful legacy ed25519
verification routine (it accepts a real `chat|...` signature and rejects a `chat-v2` one), so the
old-receiver check is not a stub. The transport (`relay-send|node_id|ts`) is unchanged, so the
deployed rendezvous keeps working; the binding and the version are in the inner request, which is the
part the target verifies.
