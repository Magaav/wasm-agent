> **Release-only (29/10).** The gate described here runs only when a human asks for a release;
> routine landing is focused checks plus `integrate` (`gate_verified:false`, see `AGENTS.md`). These
> numbers are not the cost of landing a wave and must not be used to price one.

Architecture laws: ARCHITECTURE.md (your brief names the ones that apply).
Off means off for the factory too (ARCHITECTURE.md law 20): a dormant feature is not built, not checked by a landing that does not touch it, and its reds are never charged to a landing.

# The factory — running a batch of delegated work to landed code

**What a landing is, in three sentences (ARCHITECTURE.md laws 14-16).** A landing has guards, never a gate: the who-check,
the branch's own rows on the merged tip, and a revert on a real red - the full suite runs beside the train (the health
loop) and at a release cut, never inside a landing. Every wait has a reason and a cap, and a wait that cannot end (an
install record for a landing that installs nothing; a quiet tree while workers always run) is refused by the landing's
own self-check. An incident is answered with a guard that costs nothing per landing, plus a revert; a new wait on the
landing path needs Fable's word and its measured cost.

This records how this repository's changes were actually produced and landed during the
first batch that used worker subagents with independent verification. It is a ledger plus
a protocol: what the pipeline is, what evidence each step must carry, what we got wrong,
and how a batch is closed. It is deliberately written from the failures, because every
rule below exists because something passed a check it should have failed.

## The pipeline

```
intake (an observed symptom, with evidence)
  -> scope        one concern, its files, its acceptance, its limits
  -> produce      a worker session, own worktree, own branch, pushed
  -> verify       an independent worker attacks the claim, not the code's style
  -> repair       bounded, once, when verification falsifies something
  -> accept       the coordinator checks the artifact, never the sentence
  -> land         merge, gate the MERGED tree, push main, delete, prune
  -> deploy       the sentinel installs and restarts; the node then runs the change
```

Two invariants hold the whole thing up:

0. **Every brief applies the subtask rule** (ARCHITECTURE.md law 17, Victor 27/11): whatever a task spots as a second
   answer to a question that already has one owner is fixed inside that task, right away - not queued for later.
1. **An agent's report is evidence, not verification.** Every acceptance in this batch
   came from re-running, re-reading, or re-attacking the artifact.
2. **No effect before its proof.** A gate receipt is bound to an exact tree; a merge
   changes the tree, so the branch's receipt never covers the merge. Re-gate the merged
   tree, then push.

## The seven verbs (12/12; `docs/EVOLUTION-PLAN.md` section 5)

One surface takes a change from a branch to the node that runs it, and it has ONE spelling per verb. Each verb reads
where its stage stands, does the one step that is due by calling the owner that already does it, and answers in one
shape whose last line is the one next command. None of them waits, and asking again starts nothing twice.

| verb | what it does | the owner it calls |
| --- | --- | --- |
| `wa factory land <branch>` | proves the branch, asks the land lane for it, approves a reviewed path when told to, reads back the landing | `landing-queue.mjs prove`, `lane-owner.mjs request`, `queue.mjs approve` |
| `wa factory health` | the full suite on the newest main, beside the train; the only thing that can revert a landing | `scripts/factory-health.sh` |
| `wa factory status [--json]` | read-only: the lanes on one screen, each number against its target | the queue's records, the release journals |
| `wa factory next` | read-only: the one command that is due, and why | - |
| `wa factory release [--commit <sha>]` | reads factory health's verdict and cuts a release of a commit it judged green; it IS the cut | `lua/core/land.lua` (the release machine) |
| `wa factory deploy [--commit <sha>]` | with `--commit`, verifies that commit or requests its downloadable release by full SHA; refuses rather than falling back to a moving target. Only without `--commit` can it use the unpinned tree path | the sentinel's `request deploy` |
| `wa factory measure` | times a fresh install and an update from the public channel, in a scratch home | `measure/update-install.sh` |

An answer is a state, the facts it read, and one `next:` line addressed to whoever ran the door - never an order about
turns, and never an errand for a person. `next: none - <fact>` is how a door says its stage is done.

**Following a proof.** When a managed operation starts a new proof for its own eligible
top-level session, the door prints an attempt ID and arms one owner wake before launch.
End the turn when no other work is ready. There is no need to subscribe again or poll.
Joining a running proof does not add a wake. A lost launch race cancels the unused wait.
The wake follows the normal pause rules; the six-hour deadline means *check the evidence*,
not *failed*. Outside that owner context the door reports no automatic wake. Use
`wa events --kind factory --json` for receipts (see [EVENTS.md](EVENTS.md)). Notification
is best effort: keep a reconciliation fallback and check the actual proof and current tip.
A green proof does not queue, approve or land anything by itself.

**Following a landing.** Ask `wa factory land <branch>` again. The request age includes preflight. While the last
log entry is the prover's slot wait, `queued` counts from that entry and `running` is zero. Once the launcher owns a
slot, `before slot` includes preflight and any wait; `running` counts from slot acquisition. `check` names the active
ship-check phase, not an individual parallel test. The last line and live log are separate from that phase.

In the lane, `queued` and `running` measure the current attempt from its queue and merge transitions. Re-queueing
starts a new clock. A merge can require another proof (#421: 296 s of a 318 s merge). With a live door slot and
fresh phase record, the answer names the merge recheck and where its log **will** be written on completion.
Without that evidence, `merging` alone does not mean tests are running.

**Following a cut.** `wa factory next` reads the release unit and the recorded steps before
recommending another action. A published node tag is not a completed release. If a step
stopped, inspect `wa land status --run <id>`. Asking the release door again can resume a
known safe stop on the same tree, not an ambiguous remote write. `--run <id>` requires the
original release journal and never creates a new one. Repeat an explicit `--until <step>`
boundary even if the run failed before reaching it. Missing evidence or a lost admission
reply calls for reading status, not submitting another cut.

**One spelling per verb (12/12).** `wa release cut` is retired: `wa factory release` absorbed it, with every
argument and every guard it had (the cut's own flags - `--dry-run`, `--no-deploy`, `--until <step>`, `--signer`,
`--run <id>` - travel through the same verb). The old spelling is refused BY NAME, from the list in
`lua/core/retired.lua`, and the refusal names `wa factory release`, so a script written against it fails loudly
instead of quietly. `--again` survives on `land` and `deploy` only, where it means *re-prove and ignore the cached
proof*; a verb asked again already continues the same work (a stopped cut, a proof in flight), so `--resume` is
retired. `ship`, `update` and `install` are not verbs: they are three of the LANES `status` shows (`deploy` and
`release` are the other two), and `--help` lists exactly the seven verbs above.

**A lane that cannot fail is decoration.** `wa factory status` names, on the screen's first line, every lane
with no measurement (`UNJUDGED deploy, release: ...`), because a lane nothing measures never turns red while the screen
reads green. The numbers come from `wa factory measure` and from the journals; a lane that loses its measurement is
deleted or given one.

Release clocks distinguish gate wall time from the sum of its checks (labelled as such for older records),
publication from completed cut time including retries. Deploy status compares the latest release-journal
attempt with the local Sentinel ledger by request time. A local request has an ID in `--json`; queue,
health, installer and settlement times all start at enqueue. Only the matching per-request installer
receipt, live or retired, can supply health. A pending request is not a measurement or a reason to replay.

## Who lands, and with whom (land-free, Victor 15/12)

**Any top-level session lands its own proven branch, in parallel with every other one, with no lease and no operator
verb.** Admission is per request (`scripts/lib/lane-lease.mjs` `authority`, the one rule the door `lane-owner.mjs
request` and the runner `q-runner.mjs` both ask): the owner named on the request must be a top-level session in the
node's ledger (no parent, not a `subagent`/`remote` task), and a subagent's shell (`WASM_AGENT_PROVENANCE=child`) is
refused at the door. A worker's request is refused BY NAME (`not_top_level`) and never stops the lane. The runner
serializes only the merge, and the train batches what can ride together.

- **The lease excludes nobody.** It survives only as how a seat (`orchestrator:<uuid>`, which is not a ledger session)
  is admitted. Two sessions asking while a seat holds the lease are both admitted (measured wall: "the lane is leased to
  orchestrator:224075fa...", gone).
- **HOLD is the operator's pause**: `lane-owner.mjs hold --why <reason>` makes the runner admit and land nothing (every
  request keeps its place); `lane-owner.mjs release-hold` lets them go on. It is never a precondition to land.
- **`lane-owner.mjs status`** says which sessions have requests in flight, one line per session.
- **An admitted request is the lane's to the end.** Once the runner admits it (a top-level owner, the exact tip, a
  green proof of that tip), the owner's liveness is never asked again: the lander passes `--lane-admitted <id>`, and
  `landing-queue.mjs land` checks only that the owner is a session of the ledger. A session that ended still lands; the
  tip is still re-checked. The owner is told the verdict (`wa steer <owner> ...`, best-effort, logged in the lane audit).

**What a rejection does depends on its class** (`scripts/lib/lane-lease.mjs` `rejectionClass`; the class is in the
request's verdict payload):

| class | causes | what happens |
| --- | --- | --- |
| `branch` | a red row the branch adds, a conflict, a moved tip, a refused policy (no green proof), a worker asking, a review that did not approve, any cause the list does not name | the SHA is closed; the owner fixes it and asks with a new commit |
| `environment` | the lander's cap, the network or the remote (`remote_unreachable`: an empty `git ls-remote` is no longer read as a moved main), the disk, a busy database, a runner that died, the lane's own owner check | the runner re-queues the SAME SHA by itself: `re-queued: <cause> (<kind>), attempt n/3`, after 60/300/900 s; after 3 attempts it is rejected with class `environment`, and the owner's next `wa factory land` reopens it |

`wa factory land <branch>` and `lane-owner.mjs request` print the `re-queued:` line. Neither class stops the lane
except a red landing (a row the change turned red), which still writes STOPPED.

**Who reviews.** A request that stops at `needs_review` - the size gate (more than 400 changed lines) or a reviewed path
(the installer, a key, the keystore, the host boundary) - can be approved after reading the diff by a top-level session using
`wa factory land <branch> --approve` (recorded as self-review). Alternatively, a read-only independent reviewer
(the second-reader pattern) reads the exact proven diff and its verdict is recorded with
`lane-owner.mjs review --id <n> --sha <sha> --verdict APPROVE|APPROVE_WITH_FIXES|REJECT --findings <text>`. Independence
is read from the ledger: the reviewer is neither the owner nor its descendant, and the session recording it (read from
the process lineage) is the reviewer or the session that started it - never the owner or its child. So the author's
own subagent cannot review it; a coordinator's, or another top-level session's, can. APPROVE queues it again with
`review: machine <session> APPROVE <sha12>`; APPROVE_WITH_FIXES and REJECT return it to the owner with the findings (a
`branch` rejection). **The lane-policy guard needs the operator or a top-level session's own recorded self-review,
never a machine review**: the lane's own rules, its admission code and the policy file are listed once, in
`policies/landing-policy.json` `person`, and a machine review of a diff that touches one is refused by name and waits for
`queue.mjs approve` - from the operator, or from a top-level session approving its own diff, recorded as a self-review
(Victor 15/12: a top-level session is free and may self-approve, lane-policy diffs included). The lane does not start
the reviewer itself.

**A flaky row does not turn a proof red by itself** (`scripts/lib/proof-forgive.mjs`, called from `landing-queue.mjs
prove`). The flaky list is the one `wa factory status` shows as `not charged (24h): flaky` (`<git dir>/wa-factory/
items.tsv`, kind `flaky`, written by factory health and ship-check's confirmation). When every red row of a proof is on
that list, each is re-run ALONE on the proof's tree (`scripts/lib/health-row.sh` `health_row_at`) and charged to the
branch only if it is red alone AND the branch changes a path of a module whose `checks` name the row
(`factory/module-map.json`). A row that did not run alone is never forgiven. A proof whose every red row was forgiven is
green, its log says `forgiven <row>: <why>` for each, and its record carries `forgiven`.

**Who proved, who approved, who acted** (session-control C, Victor 16/12: "just informative"). `wa factory land` and
`wa factory status` (and `--json`) print ONE line per branch: `proof started by <s> · approved by <s> · last <who>
<action> <age>`. The queue's log table is the one owner (`landing-queue.mjs who [--branch <b>]`): the prover of the
branch's newest round, the newest approval made through the door, and the newest of those or a landing. The door's own
acts - an approval, a request queued for the lane - are one `factory-act` row each (`landing-queue.mjs act`). The
screen shows the two newest branches; `--json` carries every branch acted on in 24 h.

**The starter of a proof is told when another session acts on it.** A prove, an approval or a request by a session
other than the one that started the branch's current proof posts one note:
`wa session note <starter> "<actor> approved|queued|re-proved <branch> (#<id>)" --by <actor> --label Factory`
(`WA_FACTORY_NOTE_BIN` names another binary - the fixtures' stub). It is best-effort: a note that is not posted is a
line in the answer (`note to <s> NOT posted (...)`), never a failed step. Until `wa session note` is on main
(change/session-note) every note reads as not posted.

**A session spends its own rounds.** `NEEDS A HUMAN` comes after `WA_PROVE_ROUNDS_MAX` (3) red rounds of the SAME
session since the branch's last green, and the label names whose they were: `rounds spent by <s>: another session or a
human may prove it again`. A prove by another session is that fresh review: it runs as its own round 1 and says
`(a fresh review: <n> round(s) before it were spent by <s>)`. Nothing refuses a prove on its rounds; the factory
screen's `needs a human` count is still per branch.

## Batch ledger (first batch, 2026-09-29)

| concern | branch tip | state | evidence carried |
| --- | --- | --- | --- |
| child receipts carry provider/model/usage | `5d93838` | accepted | host tests, gate receipt, live probe against a mock model |
| budget refusal names its provenance | `58176ad` | accepted | 13-check focused test; gate green; refuted the original premise |
| a child session is serialized by durable records | `c860b39` | accepted | new test + falsification by disabling the check; whole-package diff compared against base |
| `/update` refuses when no watcher can claim it | `7180d68` | accepted | 28-check focused test, live route test, gate green after a repair |
| gate owns its build parallelism | `747449e` | accepted | two full gates on one tree, sampled peak `rustc`, mean CPU; default left unchanged on purpose |
| a model is refused by protocol, at request and at launch | `0c08569` | accepted | 52-check test, live catalogue probe, gate green |
| role-scoped authority to move `main` | `f269b97` | in repair | 25-check oracle; falsifier broke the claim, not the mechanism |
| peer shell survives a missing cwd | (in flight) | producing | — |
| a script against embedded Lua says so | (in flight) | producing | — |

The `state` column is the batch's working state **on 2026-09-29, not a live status**: the table was written
before the batch's first landing, and its last three rows were still moving then. What each of them ended
as is the landing table in the "Batch 1" section below: the two `(in flight)` rows are landing 2
(`878b60b`, the peer-cwd fix and the embedded-Lua notice) and `f269b97` is in landing 1 (`d192fdf`).

Superseded: the first `/update` draft (a luna worker's WIP) — kept, not merged, because a
later branch solved the same concern with tests.

## What verification actually caught

Recorded because the *rate* matters more than any single find. Of eight concerns, **four
were changed by verification**, and two of those were claims I had already repeated to the
operator:

- a "green" gate that never ran past an undefined `$ROOT`, and a focused test that was
  silently testing the binary's embedded Lua instead of the tree;
- a premise I stated twice ("seven children died before their first provider call") that
  was simply false — the ledger showed 8–45 assistant turns each;
- numbers I quoted from a worker's table with two columns swapped;
- a fail-closed guard that refused five models its route genuinely serves.

The pattern in every case: **a claim checked against the wrong artifact, or against an
assumption nobody owned.**

## Landmines found, with their detection

Each of these cost real time in this batch; each has a cheap detector.

| landmine | shape | detection |
| --- | --- | --- |
| shell argument rewriting | MSYS turns `/FI` into `C:/Program Files/Git/FI`, and `origin/x:path` into a backslash path — a probe or a `git show` fails or silently misbehaves | `MSYS_NO_PATHCONV=1` for the affected command; the `/update` probe would have refused *every* update on Windows without it |
| the lane's own switches ride into the gate | `MSYS_NO_PATHCONV=1`, set so the lane's own `--repo` argument survives, reaches every native process the gate spawns — `/tmp/wa-instances-…` becomes `C:\tmp\…`, the node-instances suite fails 10 of 62 with both sentinels started but not answering, and the nested verdict read dies on `C:\tmp\…` | `scripts/merge-lane.mjs` drops its own variables before the gate and records `gate.environment_dropped`; `scripts/test-merge-lane.mjs` fails if `${MSYS_NO_PATHCONV-unset}` is not `unset` inside the gate |
| embedded-Lua fallback | `WA_SCRIPT=… wa` without `WASM_AGENT_LUA_ROOT` loads modules compiled into the binary, so a test of a tree edit tests nothing | set `WASM_AGENT_LUA_ROOT`; a stderr note when the embedded copy is used is the fix in flight |
| a client-side hook is not a boundary | hooks do not run for `cherry-pick`, `revert`, `rebase` on this git, and `--no-verify` skips them | treat hooks as convenience; the enforcement point that cannot be skipped is on the remote |
| profiles live outside git | a subagent profile's model/limits changed and no one could date the change | the profile is live config; journal it, or record the effective limits on the child receipt |
| machine-wide measurement | "20 rustc, 91% CPU" was counted across the whole box while other children built | sample the process tree, not the machine; state the sampling method with the number |
| shared hot file | five branches each added one line to `scripts/test.sh`; three touched `subagents.rs` | make the gate discover tests by convention so a new test is a new file; one hot-file editor unlanded at a time |
| two proofs of one branch (15/12) | two sessions proved `change/land-free` 33 min apart: two of the five slots, both then queued on the same suite and component locks in the one worktree, for one answer | `landing-queue.mjs prove` refuses a second prove of a live one as `prove_running`, naming the pid and owner; wait for its line in `landing-queue.mjs history` |
| a queue import the snapshot lacks (02/12, 11/12, 15/12) | `landing-queue.mjs` (or a file it imports) imports a new local module that `QUEUE_CODE` does not list; a waiter re-executes from main's snapshot, cannot start, and is never granted - found three times by a red 45-minute proof on `landing-queue-lane` | `check prove-budget` (`scripts/test-prove-budget.mjs` case 8) follows every local import and fails in a second, naming the file to add to `QUEUE_CODE` |
| a check name nothing runs (15/12) | `factory/module-map.json` named `prove-budget`, but `scripts/fast.sh` had no such line (only the full gate ran it), so every proof skipped it in silence - which is why the row above never caught its own bug | `check module-map-check-names` fails on any module-map check name `fast.sh` does not define; a new test needs its `check <name> ...` line in `fast.sh`, not only a module-map entry |
| a red row that is not the branch's | a proof is red on a row the branch does not touch; the usual causes are a flaky row (`scripts/test-codemode-globals.lua` 15/12) or machine load | before working on it, read the flaky rows in `<git dir>/wa-factory/items.tsv` (kind `flaky`) and main's last verdict in `~/Work/missions/main-health.json`; prove re-runs a flaky-listed row alone and forgives it by name unless the branch touches its module (land-free item 5) |
| a proof run from inside a wa turn (15/12) | `mission.sh prove` from a wa session ran the ship check under `wa serve` with `WASM_AGENT_IN_TURN=1`: install-guards and update-two-truths refused ("inside a turn running on the node it would replace") and were red, green in main-health | prove runs its ship check outside any wa process tree (`systemd-run --user`) without the turn markers, and says so on its first lines |
| a file with no module (15/12) | 22 tracked paths (lua/core/mcp_events.lua, run_follow.lua, ten test rows, ...) reached main unmapped, because `scripts/test-module-map.mjs` ran only in the nightly full gate; the map was red on main and no proof selected checks for those files | `check module-map` is a core check (every proof runs it, ~6 s): a branch that adds a file names its module in `factory/module-map.json` (`row-<name>` for a Lua row, `lua-core-<name>` for a core file) or its own proof is red |
| a branch's own red stops the whole lane (15/12) | #213's red at the door wrote STOPPED and #214, proven, waited 24 min for a person | a red found before the push (`own_rows_red`, `rows_red`, conflict, stale proof) rejects only that request; the owner is told, and told when a stop does happen, with the clear command (`rejectionStopsTheLane`, q-runner `onRejectedTold`) |
| a generated file stale after merging main (15/12, 8 proofs) | `lua/core/refusal_codes.lua` etc. right on each side, stale on the merged tree | every proof runs `scripts/regenerate.sh`: what it wrote is amended into prove's merge commit, or - when no merge was needed (the branch's own change, or main merged by hand: 5fbd70d1b, 03759fa20) - is one commit of its own (test-landing-queue-prove 1e) |
| a proof red for where it ran, or refused for no owner (15/12, 28 min) | `mission.sh prove` from a wa session inherited `WASM_AGENT_IN_TURN`/`WASM_AGENT_PROVENANCE` (install-guards, update-two-truths: 'refused inside a turn'); a mission whose worker had ended had no session to own the proof | `mission.sh prove` starts the proof without those two markers, and with no lock or presence session takes the calling session (`lane-guard.mjs callerSession`, read before the markers are dropped, so a subagent is still not believed) (test-mission.sh, law 22) |
| rerere replays an old resolution (15/12, twice) | `rerere.enabled` is on in the operator's git config, so a queue merge silently reused a wrong resolution | every merge in landing-queue.mjs passes `-c rerere.enabled=false`; a source check in test-landing-queue-prove holds it |
| a local hides an import (15/12) | `const held` over an imported `held()` crashed `lane-owner.mjs status` on main | `check import-shadow` (core): no scripts/ .mjs declares a name it imports |
| too many proofs at once (15/12) | five slots on 16 cores: a proof alone took a median 625 s, with 4-6 beside it 1417 s, for no more proofs landed per hour (359 records) | the default is a fifth of the cores (`scripts/lib/prove-budget.mjs`, 3 on 16); `WA_PROVE_SLOTS` overrides |
| a check script not named test-* (15/12, reverted e22c1d764) | `check module-map node scripts/module-map-own.mjs`: required-rows' carrier walk counts a non-test script under scripts/ as one the runner USES; it named factory/module-map.json, so every mapped helper answered "the whole suite". The branch proof passed (the file was a changed path there); health on main was red and reverted it | `check trap-guards` (core): every script a fast.sh check runs is named test-* (the seven older ones are listed by name) |
| a relative git common dir (15/12) | in the canonical checkout `git rev-parse --git-common-dir` answers ".git"; main-health's record generator ran in another directory (ENOTDIR) and the row record was never regenerated | `check trap-guards`: every non-test script asks with `--path-format=absolute` |
| module-map.json conflicts on every parallel landing (15/12, #612) | every branch appends modules to one 60k-line file; a text merge conflicts, and the door refused a proven branch after its proof | landing merges run the driver scripts/lib/module-map-merge.mjs (merge by module id; .gitattributes names it, scripts/lib/merge-drivers.mjs turns it on); `check module-map-merge` holds it on real git merges, the door's merge-tree included |
| a module every row loads makes every proof the whole suite (15/12) | lua/core/path_guard.lua is read by 539 rows, paths.lua by 500, bash_changes.lua by 298 - at start, not because they test it - so one edit there was a 20-50 min proof | Law 14 in scripts/lib/recorded-readers.sh: a path more than `WA_WIDE_READERS` (120) rows read selects only the rows named for it (test-path-guard*.lua) and every check; the rest run in main-health, which confirms, bisects and reverts a red. Measured: path_guard 539 -> 13 rows, bash_changes 298 -> 6 |

## The landing procedure

1. **Pick the tree.** Merges happen in one sanctioned tree on `main`, by absolute path.
   A node's own worktree is for its branch; a worker's worktree is its branch's.
2. **Merge the reviewed tip** with `--no-ff`, naming the branch, or pass an explicit
   merge message — git's `Merge commit '<sha>'` default is refused by the guard.
3. **Gate the merged tree when the landing is a release.** The branch's receipt does not cover the
   merge. Record exit status, the skip count, and every failure verbatim. `scripts/merge-lane.mjs` is this step
   plus the two before it, run in a disposable clone; see "The merge lane" below. Since 2026-10-02 its
   default is `--gate-mode none`: an evolution landing is merged and reported, and the full gate belongs to
   a release (`scripts/wave-release.mjs`), which gates the exact tree it will name.
4. **Push `origin/main` and read the ref back.** A push that reports success and a ref
   that matches are two facts, not one.
5. **Publish the node binary for the landed sha.** A node that cannot compile installs the published
   `node-<sha12>`, so a landing that changed a compiled input is not done until that release exists
   (`docs/COMPONENTS.md`, "How a landed commit gets its binary"). One command on the canonical checkout,
   after step 4: `bash scripts/publish-node-binaries.sh --ensure --publish --target
   aarch64-unknown-linux-gnu --commit <landed sha>`. `--ensure` answers in seconds when a published
   release already covers the commit's compiled inputs, so only a real change builds (measured 73 s warm,
   ~7 min cold, on wasm_the_first); `--publish` creates the release and is idempotent.
6. **Prove integration before deleting anything.** `git branch -d` is not proof: on git
   2.55 it deletes a branch whose tip lives only in its own upstream. Use
   `git branch --merged main` or `git merge-base --is-ancestor <tip> main`.
7. **Delete the branch, prune the worktree, release the session workspace.** Keep the
   transcript; the tree is disposable, the evidence is not.
8. **Deploy through the sentinel**, never from inside a run: queue the request, then read
   `installed.txt` and `deploy-result.json` rather than trusting the request's receipt.

## The merge lane (2026-09-29)

Integration was the last step a person did by hand. This is the lane that does it instead: a
deterministic spine that produces a *tested candidate*, one main-mover that may push it, and a
reserved merger who decides what a script cannot. The serial resource is not the merge commit — it is
the gate. A merge costs a second; the gate on the merged tree costs ~15 minutes at
`WA_GATE_JOBS=2`, so **~4 landings/hour is the ceiling no matter how many producers run**, and
batching is the only lever that moves it (batch 1 gated seven verified branches in one run,
`d192fdf`).

### The front of the lane: the record, the rule, the trigger (2026-09-30)

A delivery enters the lane through its record: one JSON file per delivery in the sentinel's `deliveries`
store, holding the branch, tip, tree, producer, the reviewer's verdict on that exact tree, the admission
decision, the lane's outcome and the landing sha. `node scripts/delivery-admission.mjs check <delivery>`
answers whether it may enter - branch pushed, an independent review naming the same tree, no unresolved
`summary_exceeds_code` finding - and refuses by naming the failed condition. `delivery-admission`
(schedule, deterministic) emits one `delivery.admitted` event per newly-admitted delivery; `delivery-lane`
wakes on that event. See `scripts/delivery-admission.md`.

### The spine — `scripts/merge-lane.mjs`

A `run`-class script: no model, no inference, one JSON object on stdout, human lines on stderr. It
reuses `skills/git-orchestrator/scripts/audit.mjs` for discovery (fetch, every tip's state,
`git merge-tree --write-tree` per tip, worktrees) and adds only what the audit does not do: build the
candidate, gate the merged tree, and say so in one object.

```
node scripts/merge-lane.mjs --repo <path> [tip ...] [--all-pending] [--jobs 2] [--json <file>]
```

| phase | what it does | what it cannot do |
| --- | --- | --- |
| discover | the audit, in the repository it was pointed at | claim integration is complete |
| prove | per input: `rev-list --left-right --count <base>...<tip>`, subject, `merge-tree --write-tree <base> <tip>` | resolve a conflict |
| build | `git clone --local` into a temp dir, a `lane/merge-<utc>` branch, then `git merge --no-ff -m "merge(<branch>): …"` per accepted tip, in order | touch the source repository, or merge a tip it has not identity-checked |
| check | `git grep --cached -I -l $'\r'` on the merged tree (the `pre-commit` rule, which a merge does not run) | — |
| gate | `bash scripts/test.sh` in the clone with `WA_GATE_JOBS`, inside a `scripts/gate-lane.mjs` slot (`acquire`/`release`); exit, wall ms, log + sha256, skip count from the gate's own `smoke ok (N skipped)` | call exit 0 without that line a pass |
| report | one object: per-input state, the candidate tree and branch, gate exit/skips, timings, `push_precondition` | push |

Exit codes: `0` pass (or nothing to merge), `2` a named blocked input, `3` the merged-tree gate
failed, `4` usage/repository error, `5` discovery could not establish the base or an input, `6` the gate
lane granted no slot, so the merged tree was not gated. Two seams exist for tests and only for tests:
`--gate-command` and `WA_MERGE_LANE_AUDIT`; both are recorded verbatim in the output, so a run that used
them cannot be mistaken for a real gate.

The gate runs inside the lane's reservation (`docs/CONCURRENCY.md`, "Lane reservations and the serial
gate"): this script takes a slot with `acquire`, keeps its own runner and its own verdict, and calls
`release` when the gate ends. A lane that cannot be consulted is **fail open** - a named notice on stderr,
`gate.lane.mode: "unavailable"`, and the merged tree is gated anyway; `WA_GATE_LANE=off` produces the same
outcome deliberately, by name. A lane that is *reached* and refuses is **fail closed and terminal**: the
gate does not run, `gate.refused` is set, the verdict is `gate_refused` and the exit is `6` - never the
`merge_only` that would read as "merged, nothing to gate" - and nothing is retried.

Discovery errors are classified rather than swallowed: one that touches the base or a named input stops
the run (`5`), while one that does not — a sibling's branch moving while this run reads the world, a
live `origin` head that differs from the fetched refs — is reported in `discovery.warnings` and does
not block a candidate whose own inputs are re-proved by SHA. With `--all-pending`, discovery *is* the
input list, so every discovery error is fatal there.

Facts it always states, because a landing needs them: the base ref before and after
(`main_moved_by_this_run`), `pushed: false`, the exact SHA of every input, the merge commit each input
produced, the candidate tree, the gate's own admission row (`gate.lane`, and `gate_lane` in the finish
receipt: the slot it waited for and the wait `gate_ms` leaves out), and `push_precondition` — which is
only `can_push: true` when the verdict passed *and* the base ref did not move while the candidate was
built.

### One main-mover — the mechanism this repository already had

No new lock was written. Two existing mechanisms already answer "who may move `main`, and how is a
dead holder reconciled":

- **Authority.** `.githooks/pre-commit` and `.githooks/commit-msg` decide who may commit on `main`
  from the host's answer about the process (`WASM_AGENT_PROVENANCE`: `orchestrator` = a run of a
  session, `child` = a bounded subagent task), and they judge a merge by its *subject naming the
  branch it merged* — which is why the spine passes an explicit `merge(<branch>): …` message instead
  of letting git write `Merge commit '<sha>'`.
- **Exclusivity, durable and reconcilable.** `rust/wa-jobs` claims deliveries atomically inside one
  SQLite immediate transaction, and "one delivery per job runs at once" (`docs/JOBS.md`). The one
  process that may consume them holds the sentinel's exclusive OS runner lock,
  `<sentinel>/runner.lock` (`rust/wa-sentinel/src/jobs.rs`, `try_lock`: "another sentinel owns the
  runner"), and on acquiring it calls `Store::recover()`, which flips deliveries left `running` by a
  dead holder to `unknown` — "sentinel restarted; reconcile external effects before retry".

So the main-mover token is **one delivery of one job, id `merge-lane`**, whose action is a single
`run` step pointing at this script. The holder is identifiable without reading a process list: job id +
delivery id + `started_at` in `<sentinel>/jobs.db`, readable with `wa-sentinel jobs history`. It is
reconcilable after a death because the lane's only external effect is a disposable clone plus its JSON:
the delivery is `unknown`, never replayed, and the next holder reads what the dead one left (the
retained clone and `gate.log`) instead of guessing. The key this introduces is the job id `merge-lane`;
the `run` action requires an absolute, allow-listed script path, so installing it is an operator act.

### Per-landing or batched — with the numbers

| gating | gates per batch of k | attribution | measured |
| --- | --- | --- | --- |
| per landing | k | the branch's own receipt | 965.7 s at `WA_GATE_JOBS=2`, one tree (`docs/EVOLUTION.md`) |
| batched | 1 | the merged tree, not the branch | batch 1: six branches, one gate, green |

The gate is ~860 s on a real `wa-finish-gate.json` at `WA_GATE_JOBS=2` and 965.7 s in the controlled
pair in `docs/EVOLUTION.md`; a measured lane run today is in the table below. Batching therefore buys
`k`-fold throughput and spends attribution: a red gate names the merged tree, so finding the input that
broke it costs one re-run per subset. The honest rule: **batch independent, reviewed inputs; gate per
landing when one delivery must carry its own receipt** (a contract change, a risky platform path, an
input whose review is thin). `--partial` exists for the middle case — gate the accepted subset, keep
the blocked input named, and still exit nonzero, because a batch with a blocked input is not a success.

### Measured, on the real pending branches (2026-09-29)

Real runs of the spine on this repository's own committed `change/` tips, at `WA_GATE_JOBS=2`, with the
gate a real `bash scripts/test.sh` in a disposable clone (`--gate-command` was not used):

| run | inputs (exact SHA) | candidate tree | discovery | clone | merges | gate | verdict |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | `380e168` (`change/wa-session-08cb06ff…`), `54b7874` (`change/wa-session-e6bfc741…`) | `ee9c46bc` | 26.7 s | 0.38 s | 1.4 s | exit 1, 688.8 s, no verdict line | `gate_failed` (exit 3) — the lane's own `MSYS_NO_PATHCONV=1` |
| 2 | `380e168`, `ee15da23` (that branch moved between the runs) | `200309f2` | 277.2 s | 0.66 s | 2.0 s | exit 1, 907.6 s, no verdict line | `gate_failed` (exit 3) — `scripts/test-openai-sub.cjs`, **not attributed** |
| blocked | `dcf49653` (`wip(update): check sentinel before queuing deploy`, 45 commits behind) | base tree `8f50e352` | 23.7 s | — | — | not run | `blocked` (exit 2): the tip is named, with `content: Merge conflict in lua/core/update.lua` |

What these runs establish, and what they do not:

- the spine never pushed and never moved `main`: `pushed: false` and `base_ref_before = base_ref_after =
f962844` in all three, and the source worktree was clean after each;
- the candidate merges are real merges of the exact proven SHAs (`merged: true`,
`identity_checked_in_clone: true`, a `merge_commit` per input), and the candidate's LF check was `clean`;
- run 1's gate failure was the lane's own environment, and run 2 proves it: `node instances` failed 10 of
62 in run 1 and passed 62 of 62 in run 2, with the same kind of candidate and the leak removed;
- run 2's gate failure is **not** attributed to anything yet. `scripts/test-openai-sub.cjs` fails inside
the gate but passes standalone in the same candidate clone, both with `TEMP=/tmp` and with a native
`TEMP`, so neither the merged tree in isolation nor the temp-path mechanism explains it. That is an open
input for a merger, not a property of the batch, and it is exactly the case this section hands to the
reserved merger;
- discovery is dominated by the audit's worktree inspection, which scales with the number of worktrees on
the machine rather than with the number of inputs: 345 worktrees → 20.7 s of the 26.7 s total, 734
worktrees (three children active) → 270.4 s of the 277.2 s total. Fetch, PR discovery and the merge proofs
together stayed under 5 s.

Two of these three runs ended in a failed gate, and that is the honest shape of the result: the lane's job
was to make the merged tree's verdict impossible to misread, and it did — including naming its own
environment as the cause of the first one.

### What needs judgement, and what does not

Decidable, so the spine does it: fetch, per-tip state, mergeability against the target, the identity of
every SHA it merges, the merge itself with `--no-ff` and a subject that names the branch, the LF
invariant on the merged tree, the gate on the merged tree, the exit code, the skip count, and the JSON.

Judgement, so a **reserved merger** does it — the lane reports, it does not decide:

- an **ambiguous conflict**: which intended effect wins, or that the tip is held for its author. A
  mechanical overlap that preserves both effects is not ambiguous; a product or contract choice is;
- a **conflicting contract** between two accepted deliveries (both are "right" and only one can win);
- a delivery whose **review falsified its claim** — the spine cannot see review, and a tip that is
  merely committed is not a tip that is accepted;
- a **failed merged-tree gate**: diagnose and repair, or name the input to hold and re-run. The failure
  is a fact about the merged tree, so the merger also owns the bisect;
- the **order** of inputs, when a conflict depends on it (`--all-pending` sorts by ref name; naming the
  order is a decision), and whether to land the batch or split it.

What a merger must **never** do: drop commits, force-push, reset shared `main`, call a failed gate
success, land an unreviewed tip, or read `--partial` as a pass. The spine refuses the mechanical
versions of the first four by construction (it never pushes, and a blocked input is never a success);
the rest are decisions, and that is the point.

### The boundary, and the identity automatic merging needs

A client-side hook is not a boundary, and this repository has measured its own limits
(`scripts/test-main-guard.sh`): `cherry-pick`, `revert` and `rebase --onto` never consult a hook,
`--no-verify` and `git -c core.hooksPath=` skip them, and `git update-ref refs/heads/main` moves `main`
from any worktree. So an automatic merge needs two things the lane does not supply:

1. **a named identity** — the lane commits as `merge lane <merge-lane@wasm-agent.invalid>` (recorded in
the output as `identity`) and every merge subject names the branch it merged, so a `main` commit from
the lane is attributable without a trailer a merge cannot truthfully carry;
2. **a remote-side enforcement point** — branch protection on `origin/main`, or a `pre-receive` check
   that refuses a non-merge update. Until one exists, `push_precondition` is a client-side check and
   nothing more.

### Still the owner's decision

- **Install the job.** `merge-lane` as a `run` job (absolute script path, `WA_SENTINEL_SCRIPTS`
  allow-list) and who may hold it. The lane is a protocol plus a script; it does not install itself.
- **The remote boundary.** Branch protection or a `pre-receive` check on `origin/main` is the only
  unskippable enforcement point, and it is a repository setting, not a file.
- **The batch policy.** How many inputs per gate, when to prefer per-landing gating, and who is the
  reserved merger for a given batch.
- **Whether the lane should push at all.** It does not, today: the push stays the merger's act, and the
  lane's job is to make the tested candidate and the preconditions impossible to misread.

Done since this list was written: **the lane's own test runs in the gate.** Five tests tonight's
deliveries shipped unrunnable are wired into `scripts/test.sh`, each next to the kind of check it is
(`bcdda53`): `scripts/test-merge-lane.mjs` (`70` checks, not the 67 this list used to quote - counted by
running it on this tree), the gate lane's own `scripts/test-gate-lane.cjs`,
`scripts/test-delivery-admission.mjs`, `scripts/test-telemetry-lock.sh` and the `openai-sub` levels check.
They add ~48 s, and the gate is green with them.

## Modules — a feature that is one directory (2026-09-29)

A new capability enters this repository as **a module**: `modules/<id>/` with a `module.json`, listed
by a Lua route that reads the directory, and removed by deleting it. `docs/MODULES.md` is the short
form (add path, remove path, proof); this section is the part that belongs in the factory ledger —
the exact commands and why they are the whole story.

**Remove a module.** No registry, no route table and no document outside the directory names it, so
there is nothing else to edit:

```bash
git rm -r modules/<id>
git commit -m "remove module <id>"
```

**Put it back.** The tag is written in the module's own manifest when it is added
(`module-<id>-v<version>`), so recovery works after the removal is committed and merged:

```bash
git tag module-<id>-v<version>                    # when the module is added
git checkout module-<id>-v<version> -- modules/<id>   # when it is wanted back
```

A module nobody asked for is off, and the ask is data (`WASM_AGENT_MODULES=<id>`, or `"enabled": true`
in its manifest), so an ask that still names a deleted module is an ask about nothing rather than an
error — one deletion fewer thing to keep in step.

**The proof is the deliverable.** `bash scripts/test-modules-removal.sh` asserts (a) the module is
listed and mounted while its directory exists, (b) no listing mentions it after the directory is
deleted, (c) the host page mounts nothing for it and reports no error, and (d) **no file outside
`modules/<id>/` names that module's id** — before *and* after the deletion, over every file in a
scratch copy of the tree, which is the assertion that makes "removed completely" a measurement
rather than a claim. `--render` adds the headless render of the host page.

## Batch hygiene

- **One hot-file editor unlanded at a time.** Five branches on `scripts/test.sh` is the
  cost this rule exists to prevent.
- **Idempotency keys on every message to a worker.** A repeated instruction must not
  produce a second turn of work.
- **Never retry an effect whose outcome is unknown.** Reconcile read-only first; this
  applies to a send, a deploy and a merge alike.
- **A superseded branch is marked, not deleted, until its replacement is landed.**

## Batch 1 — verified and deployed (2026-09-29)

Nine concerns, three landings, one deploy. This is the first batch produced under the
pipeline above, so its numbers are the baseline for the next one.

**Landed** (`main`, remote heads = `main` only):

| landing | content | gate | result |
| --- | --- | --- | --- |
| 1 | the seven verified branches | full gate on the merged tree, green | `d192fdf` |
| 2 | peer-cwd fix + embedded-Lua notice | full gate on the merged tree, green | `878b60b` |
| 3 | the node branch's docs (this file, EXECUTION.md, the notes-to-self rule) | none — docs-only, three files, and the deploy's own gate covers it | `b83ccae` |

**Deployed**: `installed.txt` = `b83ccae`, branch `main`, built by `deploy.sh` at
`2026-09-29T15:01:17Z`; node sha `ac25bbd9…`, sentinel sha `f265cf69…`, watcher
`15928 → 11972`. The deploy built the new node from the canonical tree, proved it on a
scratch port ("it answers") and only then waited for idle — the swap was blocked by the
coordinator's own turns, which is why it sat in `busy after 60s; waiting for the turn to
finish` for several minutes.

**`verify-install.sh --json`: 14 of 16 pass.** Failing, and pre-existing rather than
caused by this batch: `skills/git-orchestrator/SKILL.md` and
`skills/git-orchestrator/scripts/audit.mjs` differ between the repository and
`~/.wasm-agent/skills/`. Measured: the shipped copies are from **2026-09-26 20:59**, the
repository's from **2026-09-29 11:34** (108 and 101 differing lines). Cause:
`upgrade.sh` ships a skill only `if [ -n "$SOURCE_ROOT" ] && [ -f "$SOURCE_ROOT/skills/$skill/SKILL.md" ]`
(`upgrade.sh:363-365`), and `SOURCE_ROOT` is derived from the directory holding the new
binary (`upgrade.sh:69`) — so a deploy that stages the binary anywhere outside a checkout
silently ships no skills, while `verify-install.sh` still compares them. The two failures
survived an authorized install, which is exactly what the earlier note said would happen
until the shipping path itself is fixed.

**Facts worth carrying into the next batch:**

- Three gate runs were needed for one batch, all at `WA_GATE_JOBS=4` to keep the machine
  usable; that knob was written by this batch and used in anger for the first time on its
  own landing.
- Four of eight concerns were **changed by verification** — including two claims the
  coordinator had already repeated to the operator. Self-report is evidence, never proof.
- The remote branch set is `main` only: every landed branch deleted, and the dead
  luna WIP abandoned rather than merged.
- The canonical checkout is the sanctioned merge tree, by absolute path. It was 17 commits
  behind `origin/main` before the first landing; the landing path's own first step now
  refuses that state, which is how it was found.
- `runtime-worktree.txt` pointed at the node's own worktree, so a deploy would have built a
  tree missing the whole batch and the guard would have refused it. It now names the
  canonical tree. A deploy's source and the sanctioned merge tree should be the same tree.
- `wasm_the_first` is a **local-only** branch: `origin/wasm_the_first` has never existed, so
  it must be merged by its local ref, not a remote-tracking one.
- GitHub ssh auth failed intermittently for ~10 minutes (same URL, same key, succeeding
  from one worktree and failing from another), then recovered. Retry the network step and
  read the ref back rather than concluding the repository is unreachable.
