# wasm-agent architecture

How the system is put together: what is scoped to what, what a capability tier means, and where a
concern belongs. The *UI* rules - components, spacing, balloons, what a view may do - are in
[`DESIGN.md`](DESIGN.md), and they are enforced the same way. Both are contracts: when a change
conflicts with a rule here, change the change, or amend the file first with a reason.

## 1. Scope an instruction to where it is true

The agent's instructions are assembled per turn from files, and every line of them is
paid for on every turn. So an instruction lives where it is true, and nowhere else:

| Scope | Where it lives | Injected |
|---|---|---|
| every turn, every node | `AGENTS.md` | always |
| one role | `AGENTS.guest.md` | guests only |
| one platform | `AGENTS.<platform>.md` (`AGENTS.windows.md`) | only on that platform |
| one environment | `AGENTS.<environment>.md` (`AGENTS.omarchy.md`, `AGENTS.sandbox.md`) | only on that machine, one of them |
| a technique, on demand | `skills/<name>/SKILL.md` | only when the model asks |
| a fact about a subsystem | `docs/*.md` | only when read |

**And prefer a mechanism to a sentence.** If the machine can enforce it - a path that
gets converted, a route that refuses, a startup warning, a test - then it belongs in
code, because code costs no context and cannot be forgotten. Prose is for what neither a
role, a platform, a skill, nor the code can carry.

The test for a rule is not "is it important" but "is it true here, and is it cheap". A
rule about Windows in the global file is neither: it spends tokens on Linux turns and
it teaches a node to distrust rules it cannot check.

1. Search `ui/components.js` and `ui/style.css` first.
2. If something is close but not a fit, **extend the existing component** (add a
   property, a slot, a variant) instead of forking it.
3. Only add a brand-new component when nothing existing can carry the behaviour.
   When you do, you must:
   - implement it as a custom element in `ui/components.js`;
   - style it with the shared tokens in `:root`;
   - document it in the "Component registry" below in the same change.

Duplicated markup that should have been a component is a defect.


## 2. Memory is on demand

Memory is a feature the agent uses when a task calls for it, not a dashboard.
The UI must not foreground memory: no memory counters in the status balloon, the
header, or the empty state. Surface memory only inside a turn (a `recall` tool
chip) or when the user explicitly asks for it.


## 3. Capability tiers

Tools are grouped by the role that may call them (§ see `lua/core/tools.lua`):

Roles are `master` (full) and `guest` (on demand memory); `admin` is a legacy
alias for `master`. Binding between nodes is `master:master` or `master:guest`.

| Tier | Tools | Roles |
| --- | --- | --- |
| memory | `remember`, `recall` | everyone |
| capabilities | `capabilities` (list what this role may call) | everyone |
| environment (pi) | `bash`, `read`, `write`, `edit`, `ls`, `grep` | master |
| shell | `shell` (shell on the client host, also the UI terminal) | master |
| client | `client` (screenshot, frame, mouse, keyboard, shell, CDP) | master |
| desktop | [`surface`](docs/SURFACE.md) (click-through visual guidance on this node, not the UI client) | local master, no worker or bound workspace |
| nodes | `nodes`, `remote` | master |
| spells | `spell_save`, `spell_run`, `spell_list`, `spell_get`, `spell_forget` (crystallized macros) | master |
| plugins | every WASM plugin | master |

Never expose a master tier to a non-master turn; filter schemas *and* re-check in
`dispatch`, because the model can ask for a tool it was not offered.
The `client` and `shell` tools drive a real machine — the highest-risk tiers.

A **node** has a role as well, and it answers a different question from the role
of a turn. A *guest node* exists so that a master can have something done on the
machine it runs on: it owns no worktree and no branch, so it is never named
after a directory and a rename never moves a branch on its behalf, and its own
capabilities are read-only. When a master calls it (`/node/call`, signed), the
work runs **as that master** — the session and every tool call are filed under
the master's name, never the guest's. There is one answer to "who did this?"
whether the edit happened here or on a guest. `verify_peer` refuses a caller
whose node is not a master, so a guest cannot command another node, and
`nodes.author_of` is the single gate that turns a caller into an author.

## 4. If it can be deterministic, make it so

This is the first rule of this file, and it outranks the others: **anything the machine can check should
not be prose.** A sentence costs context on every turn, is forgotten under pressure, and is argued about
when two people read it differently. A mechanism costs nothing per turn, cannot be forgotten, and settles
the argument by running.

So before writing a rule, ask in this order:

1. **Can the code make it impossible?** A path converted at the boundary, a route that refuses, a startup
   warning, a write that is atomic. Best: no one has to know the rule.
2. **Can a hook enforce it?** LF, a commit trailer, "main only takes merges". Checked at the moment of the
   mistake, in the only place that can stop it.
3. **Can a test catch it?** Then it is a fact, not a preference - and it must be provably able to fail, or it
   is not a test.
4. **Can a trigger do it on a schedule or an event?** Currency with `main`, a restart, a wake.
5. **Only then: prose** - in `AGENTS.md` if it is needed on every turn, in `docs/` if it is needed on demand,
   in a skill if it is a technique.

The test for whether something belongs in prose: *would a mechanism have caught the failure that made me
write this?* Tonight's three failures all answer yes - a context-budget policy stated in code and re-litigated
three times, scratch files with no ignore rule, and a branch shape where the roadmap said one thing and
`AGENTS.md` said the opposite. Every one was a sentence where a mechanism belonged.

**And prefer a spell over a sequence.** A procedure that works - a build, a deploy, a recovery - should be
crystallised into a spell, so it runs the same way every time, costs no model tokens to re-derive, and cannot
be half-remembered. Spells are the deterministic form of a procedure; this section is the deterministic form
of a rule.

## 5. Branch shape

Two rules that must not be confused, because they apply to different things:

- **A node's branch is its home.** It is named after the worktree, it is where the node lives, and its job is
  to stay current with `main` - a node that cannot see `main` cannot see the rules. It is not a delivery
  vehicle, and it should not accumulate work.
- **A change is a short-lived branch.** `change/<name>`, born from current `main`, one change, merged and
  deleted. A branch that lives a day cannot fall 21 commits behind, and merging it is cheap because it is
  small and recent.

The failure this prevents: the roadmap described short-lived branches while `AGENTS.md` told every agent to
treat its node branch as the deliverable - so the code followed one rule and the docs described another, and
the node's branch accumulated six commits ahead of `main` that were mostly merge bookkeeping. When two rules
describe the same branch, one of them is wrong.

## 6. Naming and execution ownership

The canonical execution concepts are:

| Concept | Definition |
| --- | --- |
| **Node** | An identity, authority boundary and supervised runtime. |
| **Session** | An independently resumable conversation. |
| **Fork** | A new conversation rooted at one exact historical message boundary. |
| **Run** | One execution within a session. |
| **Subagent** | A supervised child task with its own context and execution state. |
| **Job** | A reusable automation definition that can execute deterministic steps and invoke subagents. |
| **Delivery** | One durable occurrence of a job, pinned to its revision and source event. |
| **Operation** | Supervised external execution, such as a shell process. |

A computer can host multiple nodes; a node can serve multiple sessions concurrently;
a session orders its own runs; a run or job delivery can own subagent tasks. A subagent
has a separate session and executes runs; it is not another node. A job definition is
not an execution, and an operation is not a job. A received submission is not a
completed run or delivery.

[docs/EXECUTION.md](docs/EXECUTION.md) defines these ownership and isolation contracts. `POST /session/fork` implements exact transcript ancestry separately from delegated child linkage; see [the foundation plan and evidence ledger](docs/EXECUTION-FOUNDATION-PLAN.md). The rollout evidence is recorded separately: terminology or a contract does not claim an implementation has passed its integration test.

Three different things shared two words, and it cost a real question: `session_turns()` returns *messages*,
`turn_id` identifies a *run*, and the UI says "this turn 99s" meaning the run. Settled here, once, and chosen
to match what the words already mean everywhere else rather than what was convenient:

| Word | Means | Was called |
|---|---|---|
| **run** | one execution within a session, from accepted input to a terminal outcome (including failure/cancellation) | `turn_id`, `turn_span`, "turn" in the UI and `/health` |
| **turn** | one speaker's contribution within the run (the user's ask; the assistant's answer) | `turn_id` |
| **step** | one decision cycle: attempt inference, then execute any tools its accepted answer requests | the `turn` span, "decision" in the UI; `round` event/index in the agent loop |
| **model call** | one provider invocation attempt, including failed or timed-out attempts | `llm` span |
| **tool call** | one tool execution | `tool` span |
| **message** | one stored transcript row (user, assistant, tool, summary) | the `turns` table, `session_turns()` |
| **operation** | one supervised external execution, with identity, owner, output, cancellation and settlement | formerly the blocking internals of `host.exec`; never called a job |
| **job** | a reusable, enabled/disabled automation definition: trigger plus declared deterministic or subagent actions | new managed automation; legacy sentinel triggers are not silently migrated |
| **trigger** | the job's event/schedule matching rule; it does not execute the action | legacy `triggers.json` combined rule/action fields |
| **delivery** | one durable queued occurrence of a job, pinned to revision and source event id | new; not a run, message, or operation |

### Model-request boundaries

Each **model call** (provider invocation attempt) prepares its own **model-request
envelope**: the complete input assembled for that attempt (model, messages,
advertised tool schemas, and applicable output, reasoning, cache and streaming
options). A step normally has one model call, but can have more: a response timeout
can replay the request, and context-overflow recovery can compact and send a
*different* envelope within the same step. A step can have none when stopped before
inference; summary model calls for compaction are separate from the decision step
and may have no tools. A turn is not an HTTP request. The **prepared model request**
is what Lua assembles; the **wire request** is what a provider-specific transport
actually sends. They can differ (notably the subscription bridge). A preview of
selected configuration and tools, or a reconstructed next context, is not an
observed exact request.

The **tool surface** is the schemas advertised to the model in an envelope. The
**capability policy** is the separate authorization enforced at execution; exposing
or hiding a schema does not grant or revoke authority. A **peer transport envelope**
wraps node-to-node traffic, and a **tool-result wrapper** surrounds projected output;
neither is a model-request envelope. Qualify "envelope" when the boundary is not
already explicit. Similarly, a spell's *execution step* is not the agent's
*decision step* above, and an authentication session token is not a conversation
session (see [docs/EXECUTION.md](docs/EXECUTION.md)).

A job can queue a wake (which starts a run and can apply a skill) or deterministic execution
(which may use operations without any model inference). A tool call may await an operation or return
its explicit launch receipt. A receipt is not completion. These contracts and their enforcement are in
[docs/OPERATIONS.md](docs/OPERATIONS.md) and [docs/JOBS.md](docs/JOBS.md).

An ordinary completed conversational run has one input user turn, an assistant response, and one or more
steps. A failed or cancelled run need not reach a final assistant answer. Each step can make zero or more
model calls (normally one successful call) and execute zero or more tool calls. A step is **not** a model
call: retries and overflow recovery can add attempts inside the same step, and tools requested by an
accepted answer run before the next step. A ledger of 178 model calls and 151 tool executions counts
different events; neither total alone determines the number of steps.

Two choices worth recording, because both were the other way round in the first draft of this section:

- **"turn" keeps its meaning from every other harness and from conversation itself** — a speaker's
  contribution. Using it for the decision cycle would have renamed everything and kept the same ambiguity,
  with "turn" meaning a third thing.
- **"call" is never used alone.** There are model calls and tool calls, and one word covering both is the bug
  this section exists to end.

The renames, mechanical and in this order:

- schema: `harness_events.turn_id` → `run_id`; span kinds `llm` → `model_call`, `turn` → `step`, `turn_span` →
  `run`; the `turns` table → `messages`
- code: `session_turns()` → `session_messages()`; `memory.session_state`'s "the last turn failed" → "the last
  run failed"
- UI: "14 decisions · 19 tool calls" → "14 steps · 19 tool calls"
- docs and skills: every use of "turn" that means a run, every use that means a message, and every use of
  "decision" that means a step

This is a mechanism, not a style preference: a reader debugging a session should not have to know which file
they are in to know what a word means.

**It is enforced, and the enforcement says what it does not cover.** `scripts/check-naming.sh`, run by
`scripts/test.sh`, greps the tracked tree for the old *names* and fails if any remain. It never greps for the
word "turn", so prose is a reader's job and not the check's: `naming ok` means no old name survived, not that
every sentence was re-read.

## 7. What a contract owes the reader

Section 4 says make it a mechanism. These are the four things that make a mechanism a *contract*, each paid
for in this repository, most of them tonight.

**A contract names its mechanism.** "Deterministic" is not enough: the contract says which mechanism, by name,
so a reader can find it and a checker cannot be forgotten. The pairs in force today:

| contract | mechanism |
| --- | --- |
| branch shape (§5) | `.githooks/commit-msg` |
| never replace a better install | `scripts/deploy.sh`, step 3 |
| a tool result follows its call | `scripts/test-tool-adjacency.lua` |
| the names in §6 | `scripts/check-naming.sh`, wired into `scripts/test.sh` |
| a skipped test is reported | the suites' verdict lines |
| concurrent runs: one writer per conversation, lanes | `rust/wa-host/src/serve/scheduler.rs` + `scripts/test-run-isolation.sh` |

A contract whose mechanism is unnamed is a contract a reader cannot check.

**A mechanism states its blind spot.** `naming ok (200 files, no old names)` is true, and it is *not* "the docs
are renamed": the check greps old names and deliberately never the word "turn", because §6 keeps that word for
one speaker's contribution. A verdict read for more than it says is worse than no verdict at all, so the
contract says what its check does not cover and the reader knows which half is theirs.

**An exception carries its reason where the exception is.** A `naming-check: allow` marker, a `note:` line in
`deploy.log`, `WASM_AGENT_ALLOW_MAIN=1`: each is permitted, and each states why, in the file, on the line. An
exception without a reason is a hole.

**How a word is added.** §6's table grows by one row per concept: the word, what it means, and what it
replaced. Never borrow an existing word for a new thing - that is how three things came to share two words. A
word that crosses a boundary (a wire key, an env var, a column, a tool name the model reads) moves in one
change with both sides, and its old form survives only as a migration matcher. Renaming an *interface* - the
journal's kinds, the model-facing tool list - is a different decision from renaming an internal word, and is
recorded as one.

**An asymmetry is written down.** Foreground shell operations have an execution deadline
(`WASM_AGENT_EXEC_TIMEOUT_SECONDS`, 300s by default, or a per-call `timeout_seconds`) plus an explicitly reported 1000ms forced-cleanup
budget; a run has no wall-clock deadline. Other tools do not inherit the shell's deadline merely
because they are tool calls. `docs/OPERATIONS.md` names the actual mechanisms and their limits. Measured, not assumed: a single `bash` of 993 seconds in the ledger, and a run of 47
steps that lasted 56 minutes. Neither number appears in `docs/` today, so the next reader learns it by watching
it happen - which is the expensive way.

## Seams are WIT, and async by default
A boundary between parts of wa (host ↔ component, component ↔ component, a node ↔ the fabric API) is defined in `wit/`. Work that takes time returns a `future`; output that keeps coming is a `stream`; dropping either cancels interest. Nothing new exposes a status to poll. JSON stays only where it is the outside world's format (provider HTTP, MCP, the browser, files on disk) or a value that is JSON by nature, and such a field says so in its name (`*-json`). WIT has no recursive types, so "any JS value" stays a `*-json` string. Everything NEW is a component and async by default, short calls included (26/11); the two sections above and below this one now govern only the SPLITTING of existing host code and the merging of modules back.

## Modules over the monolith
A part that changes at its own pace, or that a node may need to replace, is a module behind a WIT seam: built, pinned and hot-swapped on its own, so a change compiles and ships without rebuilding the core (`docs/CORE-SPLIT.md` decides what leaves the turn loop, `docs/MODULES.md` how a module is laid out, `docs/HOTRELOAD.md` what reloads live). The core keeps only what must never be swapped mid-run: identity, guards, the keystore, the scheduler. A new seam is justified by a measured win (build time, swap without restart, a second implementation), not by symmetry.

**The sweet spot.** A module is a unit someone would build, deploy or replace on its own: a feature, a connector, a policy, a runtime. It is never a helper, a type or a single function. Prefer few, cohesive modules: when two modules change together in most commits, or one exists only to serve another, merge them. Every module states its measured win in its manifest (build time saved, swapped without restart, a second implementation); a module without one is folded back.

**No flip-flopping.** Split by shape before size: fix dependency direction (stable code at the bottom, volatile on top) before adding a module. Splitting and merging use different thresholds (split: ≥30% less rebuild for the files that change often, or a swap without restart; merge: co-change in >70% of the last 50 commits and no recorded win), every split or merge records its measurement in the module's manifest, and reversing one needs a new measurement showing that win is gone, never sooner than 30 days or 100 commits unless something is broken.

## The laws we learned (26/11)

One law per line, each with the incident or number behind it. A law either names the row that enforces it or the
brief that will (the table at the end of this section says which).

- **Law 1. Nothing may break the prompt cache.** A healthy call's request bytes are identical before and after any change;
  a fix that moves them is a regression even if it reads better (`scripts/probe-prompt-bytes.lua` measures the bytes).
- **Law 2. run(code=...) is the one execution door.** 30,119 of 30,119 executions since 22/11 went through it.
- **Law 3. A release is a lock of pinned, signed parts** (host, lua-core, components), and a node downloads only the parts
  whose digest changed: 1.6 MB for a Lua-only landing against 55.6 MB for the host artifact.
- **Law 4. Version folders: stage, seal, move the pointer, restart.** Rollback is the same pointer move (1663 us measured);
  blue-green is the same shape for one component and for a whole version.
- **Law 5. Fixes are logic for any model, measured before and after** (bytes, tokens, rounds, time). Prompt text grows only
  on Victor's word.
- **Law 6. Tools tell the truth.** An undeclared argument is refused by name, a refusal is never an empty answer, and a
  freshness field says what it covers (26/11: four endpoints described freshness they did not have).
- **Law 7. Waiting costs the model no turns; transport timeouts are the harness's.** A model waiting on an operation spends
  no turn; a relay that times out reports its own deadline, never the node's state.
- **Law 8. An installer acts only on the target it was given, and installer rows run only through the runner**, on scratch
  nodes - after 25/11, when a scratch run rewrote the LIVE unit and the live record.
- **Law 9. A release is rehearsed against the real fleet before a cut.** A canary that cannot see what a node serves is not a
  gate (26/11: the CLI said `not_running` while the node said running).
- **Law 10. A new tool is born as a component; an old one moves when it is touched; registration is data.**
- **Law 11. "Same program" includes the embedded Lua:** the tree a binary carries is the tree it ships with
  (`scripts/check-embedded-lua-closure.mjs`).
- **Law 12. Every new or moved component interface is async in WIT** (futures, streams, cancellation, backpressure); a sync
  export needs a reason line (Victor 26/11).
- **Law 13. A new gate runs advisory until a rehearsal is green on the real fleet; only then does it block** (26/11: the
  canary step stopped the v0.1.2 cut six times on its own defects - a gate that has never passed on the fleet is a
  source of outages, not a guard).
- **Law 14. A landing has guards, never a gate:** the who-check, the branch's own rows on the merged tip, revert on a
  real red. The full suite runs beside the train (the health loop) and at a release cut, never inside a landing.
- **Law 15. Every wait has a reason and a cap.** A wait that cannot end (an install record for a landing that installs
  nothing; a quiet tree while workers always run) is refused by the landing's self-check.
- **Law 16. An incident is answered with a guard that costs nothing per landing, plus a revert.** A new wait on the
  landing path needs Fable's word and its measured cost.
- **Law 17. One question, one owner.** Each question (how long may this wait, how is a turn drawn, how does a build get
  installed) has one named owner, and everything else calls it. A second answer is a bug even when both agree today,
  because they drift.
- **Law 18. If one fits another's path, they are duplicates and are joined.** The test: a bug fix in one would need the
  same fix in the other. Different names, files or languages don't make them two.
- **Law 19. A duplicate is fixed where it is found.** The task that spots it joins it into the owner, as a subtask,
  right away. The callers' tests are green before and after.

As this tree answered them on 27/11 (the live list, with an owner and where each merge is happening, is the second
table of `docs/missions/reports/seam-inventory.md`, and `scripts/test-one-question-one-owner.mjs` refuses a second
answer that is not named there): how long may this wait - owner `lua/core/codemode_pending.lua`, the second answers
in `rust/wa-whatsapp-index`, `rust/wa-email-index`, the four `DEFAULT_TIMEOUT_MS` copies and a per-host env knob for
each; the code-mode script pause's own totals (`lua/core/codemode.lua:281`), kept with its reason beside the same
budget; how a turn is drawn - `lua/core/cli_view.lua` draws it and `lua/core/chat.lua` draws it again on replay; how
a build is installed - `/update`, `wa update` and the installer each decide a precondition of one install.

- **Law 20. Off means off for the factory too.** Every feature, component and test group has one status in the
  feature registry - live, dormant or removed - and the build, the landing plans, health and the deploy proof all read
  it. A dormant feature is not built, runs no check on a landing that does not touch its own paths, and its reds are
  listed under its own row, never charged to a landing and never fixed forward by whoever met them. A test with no
  live feature and no owner is deleted, not repaired (01/12: the graph, dormant since 23/11, was still built on every
  proof, had 16 test files, drew 30 commits and was red on main six times in a day).
- **Law 21. The tree is lean: no zombies, no legacy.** A path that is superseded is deleted in the landing that
  supersedes it - old verb, old spelling, old flag, old installer, old test - not kept "for compatibility". What a
  new agent reads is what runs; a second, dead way to do the same thing makes it patch the wrong place. The only
  exceptions are a retired name that refuses BY NAME and points at the live one (one line, `lua/core/retired.lua`),
  and a migration with an owner and a removal date written beside it. "Done" means on main: a brief, branch or queue
  row that never landed is closed or re-briefed, never left reading as done. (13-14/12: `wa release cut` beside
  `wa factory release`; nextcloud's 21/11 installer still choosing `-gnu` and then skipping the supervisor; the
  `onSubagentReturn` hook kept dormant beside the outbox; fleet SSH recovery marked "done" in the queue for 25 days
  and never on main - each one cost a session hours and one took a peer offline.)
- **Law 22. A trap that catches twice is a missing mechanism: fix its cause, never its instance.** When the same
  failure class appears a second time - in any session, by any agent - the work that meets it stops patching the
  instance and lands the mechanism that makes the class impossible or self-correcting (a derived list instead of a
  hand-kept one, a generator run on every merge, a refusal that names the fix, a lint), with a row that fails on the
  base. The incident goes into the table below with its count and the row that now enforces it. An agent starting
  with an empty context must not be able to walk into a trap this tree has already met. (15/12, one day on avell:
  the queue's re-exec snapshot list missed a file it imports or reads three times - `proof-forgive.mjs`,
  `node-binaries.sh`, after 02/12 and 11/12; `refusal_codes.lua` went stale after a merge three times and the
  module map lost paths five times, each costing a full proof; rerere replayed an old resolution twice; a lane stop
  sat unseen for 40 minutes twice; three workers were bound away from the worktree their task named.)


### What enforces each law

A row that exists but does not test the law is not enforcement. So each CLAUSE states either the row that tests it
or the brief that will.

| law / clause | enforced by |
|---|---|
| law 1. prompt-cache bytes unchanged | `scripts/test-prompt-cache.lua`, `scripts/test-prompt-golden.lua` (measurement: `probe-prompt-bytes.lua`) |
| law 2. run(code) exists as a door (parity) | `test-codemode-parity.lua`, `test-codemode-blocks.lua`, `test-codemode-boundary.lua` |
| law 2b. the catalogue DECLARES only that door | NOT ENFORCED YET - `run-is-the-only-declared-door` |
| law 3a. release = pinned parts, download only what changed: host + components | `test-installable-by-download.sh`, `test-node-binaries.sh`, `check-release-complete.sh` |
| law 3b. the same for the lua-core part | NOT ENFORCED YET - `lua-core-is-a-signed-part` (branch not landed) |
| law 4. version folders, pointer, rollback | NOT ENFORCED YET - `change/version-folders` (rows exist there, not on main) |
| law 5. fixes measured before and after | NOT ENFORCED YET - a review law; no row can enforce it |
| law 6a. tools tell the truth: an undeclared argument is refused by name | `test-tool-arguments.lua`, `test-tool-args-parity.lua` (landed 032f4dd4) |
| law 6b. freshness says what it covers; a failed call keeps what finished | NOT ENFORCED YET - `whatsapp-index-heals-itself` / `tools-tell-the-truth` part 2 |
| law 7. waiting costs no turns | NOT ENFORCED YET - `waiting-costs-no-turns` (the wait-bound/shape rows test today's POLL shape, not the law) |
| law 8. installer acts on its target only; installer rows only via the runner | `test-installer-data-isolation.sh`, `test-install-isolation.mjs` |
| law 9. release rehearsed against the fleet; a blind canary is not a gate | NOT ENFORCED YET - `release-rehearsal` (the canary rows test canary STATES; no rehearsal exists) |
| law 10. new tool born as a component; registration is data | NOT ENFORCED YET - `capability-registration-is-data` |
| law 17. one question, one owner | `test-one-question-one-owner.mjs` (derives the private waits from the tree and refuses one the table does not name) |
| law 18. duplicates are joined, not tolerated | the joins that landed: `d580fdf1` (`test-backup-live.lua`, `test-backup-restore.lua`, `test-remote-update.lua`), `8801b311` (`test-agent-control.lua`, `test-ledger-transactions.lua`) |
| law 19. a duplicate is fixed where it is found | `docs/FACTORY.md` rule 0, applied in `docs/missions/reports/one-owner-trial.md` |
| law 11. "same program" includes the embedded Lua | `check-embedded-lua-closure.mjs`, `check-embedded-runtime.lua` |
| law 12. async WIT for new or moved interfaces | `scripts/lint-wit-async.mjs` + `scripts/test-wit-async-lint.sh` (879891bf, on `change/async-born-interfaces`, NOT landed) |
| law 13. a new gate runs advisory until a rehearsal is green | NOT ENFORCED YET - `release-rehearsal` |
| law 20. off means off for the factory | NOT ENFORCED YET - `dormant-costs-nothing` |
| law 21a. lean tree: no orphan, no retired name reachable outside `lua/core/retired.lua` | `scripts/test-orphan-tests.mjs` (fast row `orphan-tests`; its ledger `scripts/test-orphans.json` only shrinks) |
| law 21b. "done" means on main | `scripts/test-mission-queue-done.sh` (fast row `mission-queue-done`: `scripts/mission.sh queue` refuses a done row whose commits or branch are not on main; also run on the real `docs/missions/QUEUE.md`) |
| law 22. a trap that catches twice gets a root fix | the recurring-trap rows: `scripts/test-queue-code-closure.mjs` (the queue snapshot carries every file its code imports or reads); `scripts/lib/merge-drivers.mjs` + `test-module-map-merge.sh` (module map merged by regeneration, trap-guards 15/12); `test-import-shadow.mjs` (factory-root); the rest is NOT ENFORCED YET - `recurring-trap-ledger` |
| law 22. green shell followed by a supervisor failure (#416 and #417 prechecks) | `test-bash-ended.lua` and `test-codemode-blocks.lua` separate the shell exit from cleanup; `test-bash-fails-loudly.lua` collects exit 1 and stderr even when a conditional search was skipped |
| law 22. launcher age hid the slot wait and `merging` hid a 296 s recheck (#421) | `test-factory-door.lua` separates wait from active time and requires fresh phase evidence for the current check, including after re-queue |
| law 22. three workers bound away from their assigned checkout (15/12) | `test-subagent-drive.lua` rejects conflicting selectors; `test-placed-child-workspace.cjs` checks pinned HEAD on allocation, retry and continuation; `test-session-worktree-status.lua` checks both first requests against the write roots |
| law 22. native text page overflowed the batch wrapper (3 of 4 path lengths in an eight-slot probe) | `scripts/test-codemode-presentation.lua`: two independent UTF-8 cursors, unchanged whole-file edit receipt, cached neighbors and a version refusal |
| law 22. missing first-call argument shapes (74 notes across 52 sessions, 13–20/12 sample) | `scripts/test-codemode-default.lua` executes the shell and edit examples from the first request; `scripts/test-envelope.lua` removes tools and changes nested keys |
| law 22. output storage failure reported as execution failure (two successful scripts in session 2a71ced2, 20/12) | `scripts/test-codemode-model-boundary.lua`: refuse the final artifact after a write and after an unknown effect; check the next request, transcript and failure count |
| law 22. quiet retrospectives ranked as defects (29 of 35 sampled abstentions from one model; 7 of 8 from another), benefit heading lost 7 times | `scripts/test-turnfeed.lua`: shared journal grammar, qualified vs quiet notes, measured cost per session and model attribution |

**The honest count, in laws: 16 clauses. 3 are enforced by a row that tests the law itself** (1, 8, 11; the async lint, 12,
is enforced on a branch that has not landed). **3 are enforced in part** (2, 3a, 6a: a landed row covers one clause and
rest is named). **9 are NOT ENFORCED YET**, each with the brief that will. The law that is checked everywhere today
is the one about the INSTALLER and the artifact, not the ones about the model's own interface.
