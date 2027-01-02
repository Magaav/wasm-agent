# Explicit orchestration mode

`/orchestration` opens a screen (like `/login`) with this node's default and this
conversation's setting; its rows queue `/orchestration node on|off`,
`/orchestration limit <n>` and `/orchestration session on|off`, which can also be
typed (`toggle` flips this session, the command's old behaviour). `/ochestration`
is a spelling alias. Each node keeps its own default and starts with it ON and a
limit of 1 running subagent per session (08/12); a new top-level `wa chat`
session (and `/new`) takes the default as its own setting, while a resumed thread,
a child, a peer's call or a session an internal caller starts keeps what it had.

The local owner can type `/orchestration limit 12` (whole numbers 1–12; the
screen offers shortcuts for 1–4). Open `/orchestration` again to verify the
saved limit. Unlike the on/off default, this node setting applies to the next
start in **each session**, including existing ones. Direct and code-mode starts
share that session's slots (`lua/core/tool_policy.lua`). This does not reserve
workers or raise the native runtime's separate execution and queue limits
([CONCURRENCY.md](CONCURRENCY.md)).

The command menu shows the last authoritative on/off state; unavailable state is unknown,
never guessed off. Mode changes are deterministic, owner-checked and revisioned.
Mode is not placement policy: no fleet policy, scheduler ceiling or job is enabled.
Task-owned workers stay local to the selected node and inherit its provider/model.
Their clean worktree allocation uses the explicit mode's ordinary integration path,
not the disabled historical wave factory; workspace binding/dirty-source/owner checks
remain. There is no new cumulative task-time/token cap; provider/operation safety
bounds and the existing native concurrency/queue ceiling remain.

**The mode is permission only (Phase 6, operator decision).** One rule: mode on = the model of a
master session may use `subagent`; mode off = a `subagent` start from the model is refused by name
(`subagent_not_allowed`: "subagent: not allowed - this session is <master|guest|child|remote> with
orchestration off; subagents are allowed in master sessions with /orchestration on",
`orchestration_mode.subagent_permission`, checked in the model tool's dispatch). There is no routing
requirement and no floor: `write`, `edit`, `bash`, `integrate` and every other call run
directly whether the mode is on or off. Only the model's tool is asked: a job delivery, the HTTP
control route, orchestrator placement and a peer's call reach `subagents.control` directly and keep
their own rules; a child spawns only when its own locks hold `may_spawn` (`may_spawn_not_held`
otherwise, and the depth cap still bounds the chain).

On, the coordinator decides itself what to do here and what to hand to a child: a question, a
read-only inspection or short work is done directly; a concrete implementation or multi-step change
may go to `subagent` action="start" with profile `orchestration-worker`, its resolved goal, relevant
context, acceptance criteria and requested model/reasoning. A short continuation such as "go" is
resolved against the pending task, or clarified if genuinely ambiguous. Nothing here starts a child:
the child is authored by the coordinator. The exact original user row and the coordinator's
tool/receipt remain in the parent ledger; the child receives only the authored bounded handoff, not
automatic parent-history or memory injection. The operator's `<orchestration>` guide describes the CodeAct calls.
A child sees only the actions for its layer. Starting a child requires `may_spawn` and room under the inherited depth cap.

### spawn(prompt, locks)

The model's surface is `spawn(prompt, locks)`: the bounded task, and the locks the parent chooses out
of `tools`, `mcp`, `paths`, `nodes`, `budget` (time_seconds/tokens/model), `build`, `may_land` and `may_spawn`. A lock
may only NARROW what the parent holds - a request that widens is refused by name (`spawn_lock_widens`)
with what the parent actually holds - and no lock grants deploy, Sentinel or `/update`: those stay
operator guards. A profile id (`explore`, `orchestration-worker`, ...) is a SAVED LOCK PRESET: data,
not authority, clamped to the caller (a preset that says `may_land` is worth nothing to a caller that
does not hold it) and narrowed further by an explicit `locks`; a lock naming a tool the preset does not
save is refused (`spawn_lock_exceeds_preset`), never silently dropped. Landing follows `may_land`
rather than a profile: `integrate` answers `landing_requires_may_land` to a session that does not hold
it, and the `orchestration-worker` preset is simply the one that carries it. `paths` is enforced for
write and edit by name, and for `bash` by CONTAINMENT: a child holding a paths lock runs its shell in a
mount namespace (`bwrap`) whose only writable places are the locked roots, plus a private `/tmp`, so a write
outside them fails inside the command instead of being reported afterwards. The rest of the node stays
READABLE inside it - read is a `tools` lock's business, not `paths` - and it is not a chroot against a
determined command: a socket of a service the node runs still reaches past the mounts. A session with no
`paths` lock pays nothing and its shell is unchanged. On a node that cannot start that sandbox (no
bubblewrap, a kernel that refuses unprivileged user namespaces, a locked root that is gone) the command is
REFUSED by name (`bash_path_lock_unavailable`, with the node's reason), never run unconfined.

Pass `locks.mcp` explicitly for each child. Use exact tool names for a subset or a connector ID for
all its currently held tools. Omitted or empty means none, including when a parent received a grant.
The receipt records names, not a wildcard. No child obtains management or credentials. Discovery,
including search, aliases and the CodeAct inventory, uses the effective catalogue. A writing worker
can have an isolated worktree with `may_land=false`; it hands off its commit to the landing owner.

`route_task` is optional: it is no longer declared and gates nothing. It still dispatches and records
a route (`orchestration_route` telemetry) for one release, for callers that already use it.

Turning the mode on or off mid-conversation does not rewrite the system prompt or the declared tool
list: a session's prompt prefix is frozen at its first turn so the provider cache keeps hitting
([PROMPT-CACHE.md](PROMPT-CACHE.md)). The toggle is delivered as one appended `[session update]`
user-role note that states the new mode and what it means for the turn. The orchestration toggle
controls permission to delegate, not the CodeAct transport.

The reserved `orchestration-worker` profile cannot be overridden or used from a
mode-off/foreign/guest/remote context. After admission the parent returns without
waiting for worker inference and remains available. Off: the direct loop runs.
Turning off does not cancel admitted tasks. Child/completion/Sentinel notices grant
no new work authority. Child controls are scoped to their operator and layer. Ambiguous admission is
retained, never automatically retried or silently replaced by direct execution.
Attachments travel as retained image refs in the explicit handoff.

Workers implement the assigned scope, self-review honestly, run focused checks one
at a time (never the build lock or a full gate), commit locally with provenance and
hand off; the landing lane owns pushes. A worker lands only when its task says so,
and then only through `integrate` in the canonical main checkout (the brief is the
preset's `instructions` in `lua/core/subagents.lua`). Integration serializes by repository,
requires a clean owned tip and canonical main, proves merge-tree against fresh
origin/main, uses a named ordinary merge, pushes without force/hook bypass and
reads the remote ref back. Conflicts are a no-effect refusal for the worker to
resolve and recheck; semantic conflicts requiring human judgement remain blockers.
Unknown integration effects are journalled and never replayed. No full release
gate unless explicitly requested. Remote protection remains authoritative.

Local top-level masters may supervise the operator’s fleet across branches. Children can inspect
peers and deeper layers, never ancestors. `report` sends a note only to the current parent. Parents
can `steer` a running child or send a `note` without a separate lock. Follow-up work uses
`message`; unlike a note it queues a turn. Use exact IDs and stable
idempotency keys; reconcile uncertain effects before any takeover, reroute or respin. The coordinator alone decides installation
readiness and owns `/update`, UI asset publication and Sentinel. Worker profile
instructions and tool admission exclude these effects; child shells also retain
the existing in-turn installer guard. Sentinel mutating CLI
invocations refuse inherited child provenance. Unrestricted shell is not an OS
sandbox: privileged deliberate marker/file manipulation remains outside that
cooperative boundary and is never an approved workaround.

Off retains the operator-selected direct workflow. This explicit opt-in exception
does not restore the historical parallel factory, independent-review requirement,
watchers or full release gates. Workers use the same focused self-review rules;
self-review never becomes independent review. See [EXECUTION.md](EXECUTION.md),
[SUBAGENTS.md](SUBAGENTS.md), [CONCURRENCY.md](CONCURRENCY.md), [MEMORY.md](MEMORY.md)
and [SENTINEL.md](SENTINEL.md) for the existing ownership and effect boundaries.

Focused proof: `test-orchestration-mode.lua` tests defaults, owner/guest/child/CAS
and corrupt-state refusal, that no effect is gated by the mode (a direct `write`, `edit`, mutating
`bash` and `integrate` are never refused for a missing route, on or off), the
mode-off `subagent_not_allowed` refusal naming the session type, that jobs/HTTP/placement/peer
origins are not asked, `subagent` declared from the start in mode-on and absent without it,
`route_task` never declared, and the quote-aware read-only shell classifier (`read_only_command`,
still used by code mode) as a table of rows. `test-orchestration-routing.lua` and
`test-orchestration-routing.cjs` (native worker execution, a local mock provider and a private linked Git/
bare remote) were REMOVED by the subagent redesign: both named `orchestration_mode.M.admission()`, which
step 8 deleted, so they proved nothing on this tree - `docs/SUBAGENT-DEAD-CODE.md` section 3 carries the
deletion and the measurement. What they asserted still has to hold, and what holds it is above: the mode row
proves the coordinator writes directly in mode-on with no route (a direct `write`, `edit`, mutating `bash`,
`operation` start and `integrate` are never refused for a missing route), and `test-subagent-route.lua`
proves the child's route is the child's row, refused by name when it has no credential, never substituted.
`test-worker-integrate.cjs` checks real remote
readback/clean trees; `test-worker-integrate-refusals.lua` proves no-effect dirty/
conflict refusal and held unknown post-merge push, without replay. Native shell
marker and `test-child-supervisor.cjs` exercise child supervisor denial before
requests/jobs/service effects. `test-orchestration-ui.cjs <evidence>`, then
`--post`, verifies the command balloon, alias, target/single-flight, preserved
worker drafts and evidence hashes; the required UI suite includes it. Private
mock fixtures are not live paid-model or installation proof.

## Independent coordinators

An independent `spawn` gives the issuer visibility, not a child handle. The agent
strip shows `coord <short session id> | state | title` and groups the coordinator's
workers below it with `↳`. The same bounded list is available on the session read.
An accepted assignment is not a started run. `running` requires a live run; a
carried assignment or progress report alone leaves an idle coordinator `idle`.
Reports such as `blocked` remain visible after a run ends. The coordinator still
owns its workers, and its lifetime does not depend on the issuer's turn.

On resume, the runtime checks the carried assignment against the saved grant and
scope owner before presenting it as a delegated user task. Neither this task nor
the issuer can add capabilities by message. Ordinary mail, even with an
`assignment` label, remains data. A completed coordinator gets no task replay.

## Toward the master chat (plan, 29/10)

**Status: plan (29/10).** Nothing here is implemented by this document. Each step below lands with
its own measurement; a step that does not move its number is not kept.

The goal: one `wa` conversation, reachable from any device, that turns what the operator says into
parallel work - evolving this repository, evolving other repositories, and the general loops (web,
mail, WhatsApp, search) - across subagents and peer nodes, without the operator managing any of it.
This mode is the current attempt and is not reliable yet; this section is the plan to make it so.

### Words, fixed

- **Gate** means the full release gate (`scripts/test.sh`, `finish.mjs gate`, `wave-release.mjs`). It
  runs only when a human asks for a release. Landing work is **focused checks plus `integrate`**
  (`gate_verified:false`). See `AGENTS.md`. Gate timings (`MERGE-SPEED.md`, `FACTORY.md`) are not the
  cost of landing and must not be used to plan waves.
- **Wave**: the set of subagents one operator request fans out into.
- **Deploy**: the sentinel installing a build of clean `main` (`wa-sentinel request deploy`, which runs
  `scripts/deploy.sh`). It is the only way a build reaches a node - no hand builds, no hot copies.

### Who owns what

| part | owns | never does |
| --- | --- | --- |
| master chat (the node, orchestration mode) | understanding the request, routing (direct / delegate), authoring child briefs, choosing repo, task class and device, accepting results | build, land or deploy itself; wait on a child |
| subagent | one scoped task in its own worktree (or none, for general loops), focused checks, a report | merge `main`, deploy, edit outside its scope |
| sentinel (`wa-sentinel`) | everything serial, everything that must outlive or replace the node: requirement checks and provisioning, incremental builds, deploy with proof and rollback, the worktree pool, reaping, the heavy-build slot | decide what work to do |
| peers (rendezvous) | executing work placed on them; their own sentinel does their local mechanics | accept work from anything but an authenticated master |

### Task classes

| class | workspace | done means |
| --- | --- | --- |
| self-evolution (this repo) | pooled worktree | focused checks, `integrate` to `main`, sentinel deploy |
| other own repositories | pooled worktree | focused checks, `integrate`, that repository's own deploy |
| repositories whose `main` is someone else's production | pooled worktree | a **draft PR**; the master chat never merges there |
| general loops (web, mail, WhatsApp, search) | none | sentinel jobs (schedule/event/file) start subagents in code mode; outward effects go through the operator approval route |

### What the first attempt taught (wasm_the_first lineage, 18/09 - 23/10)

633 commits carry `Agent: wasm-agent node=wasm_the_first`. Verified from source:

- **Children die with the node.** "one lane was killed by a deploy restart"; a child running at a
  restart "reads `unknown`, with no replay" (`SUBAGENTS.md:257`); a deploy waited behind the
  coordinator's own turn ("busy after 60s", `FACTORY.md:363`).
- **Reports cannot be trusted as text.** Three deliveries settled `report: absent`; one worker deleted
  27 lines of another lane's doc out of scope; "Four of eight concerns were changed by verification"
  (`FACTORY.md:383`).
- **State leaks.** The 01/10 audit: 72 worktrees (36 dirty), 1,374 of 1,380 bindings still allocated
  (`WAVE-CONVERGENCE.md:554`); a run died at 1.9 GB free disk.
- **"Runs do not record why they ended"** (`ORCHESTRATION.md:132`).
- **A mode in prose does nothing.** Before `a32cca16` the coordinator could do the whole task itself;
  a bare "go" was once delegated with no coordinator inference (`ef1a7196`).
- The parallel factory (worker → reviewer → merge lane → gate) was retired on 05/10 (`b3003d54`, no
  reason in the commit). Its landing ceiling (~4/hour) was the gate, which is now release-only.

Hypotheses from reading the code, not yet confirmed by data. Neither the sandbox node nor `openclaw`
holds the 10/10 - 23/10 coordinator records (checked 29/10: no route, admission or completion rows on
either; openclaw's database ends 02/10), so the coordinator database that produced those worker
merges is still to be found:

1. A child's completion notice is stored as a user row (`completions.lua:300-303`), and the route floor
   keys on the newest user row (`memory.lua:1050`, `orchestration_mode.lua:119`), so every child report
   may force a new `route_task` before the coordinator can act - a loop that grows with parallelism.
2. After admission the floor lifts for the whole turn (`subagents.lua:624,630`), so the coordinator can
   edit the files its running child owns.
3. The mode is a per-session flag with no `enabled_at` or build commit, so "it did not orchestrate"
   cannot be told apart from "the mode was off" or "the binary predated the mode".

### Plan, in order

Each step names the number it must move.

1. **One rebuild path through the sentinel** (in flight). Host syncs `main` into the node's clone by git
   bundle (fast-forward only), then `request deploy --expected-sha`. The sentinel checks requirements in
   well under a second (stat/version files, no cargo, no network), provisions what is missing (pinned
   toolchain, Node, code-mode assets), builds incrementally on the persistent target, proves on a
   scratch port, installs `wa`, `wa-sentinel`, `ui/` and the MCP runtime scripts, restarts gracefully,
   rolls back on failure, and writes `build-status.json` (the CLI draws it). *Number:* edit-to-running
   time for a one-line Lua change and a one-line Rust change.
2. **Children survive deploys.** Blue/green node: the sentinel starts the new build as a second
   instance (`INSTANCES.md`), moves the chat and new runs to it, and lets the old one drain its live
   children before it exits. Until then, a deploy waits for running children. *Number:* children lost
   to a deploy (target 0) and deploy wait while a wave runs.
3. **Child reports handled by data.** A completion notice never counts as a user turn for the route
   floor (fix hypothesis 1 once the data confirms it). Acceptance reads the deterministic packet
   (`completions.lua:96`: branch, pushed, ahead, dirty) and the diff, never the prose; a missing report
   is a settled state with that packet, not a hang. *Number:* route calls per child report; reports
   absent.
4. **Scope locks.** A child's declared paths are locked until it settles: the coordinator and other
   children get a refusal naming the owner. *Number:* out-of-scope edits.
5. **Resources are reserved and reaped.** One heavy-build slot per node (revive the lease queue in
   `scripts/gate-lane.mjs`), a disk floor (`check-disk-floor.sh`, `jobs/disk-reclaim.json` - built,
   not shipped), and a sentinel reaper for merged/abandoned worktrees and bindings. *Number:* leaked
   worktrees and bindings after a wave (target 0).
6. **Observable mode and outcomes.** Record `enabled_at` and the build commit with the mode; emit a
   toggle event; every run records why it ended; a test that a mode-on session sends `subagent` and
   `route_task` in its tool list. *Number:* unexplained run ends (target 0).
7. **Warm worktree pool.** The sentinel keeps per-repository worktrees with warm build caches and hands
   one out in milliseconds; a fresh worktree's first `cargo test` otherwise compiles everything.
   *Number:* time from spawn to a child's first focused check.
8. **Placement across devices.** The master chat places work on peers through the rendezvous; each
   peer's sentinel runs its own mechanics. *Number:* waves completed per hour across nodes.

### Speed already measured on this node (29/10)

- Code mode: the first script in a process cost ~2.6 s (Cranelift compiling QuickJS); later scripts
  ~115 ms. Fixed by caching the compiled module (`52e6a17a`); to be re-measured after deploy.
- Web search: DuckDuckGo answers bursts with a 202 challenge, which a code-mode fan-out produces;
  fixed by falling back to Bing RSS and caching repeated queries (`0f793908`).
- Image builds compiled every dependency each time (no cache); BuildKit cache mounts added in the
  sandbox Dockerfile, and normal rebuilds move to the sentinel path (step 1).
