# Self-loop: the model's own controls for a long mission

Status 07/11: implemented in Lua (`lua/core/selfloop.lua`, tools in `lua/core/tools.lua`), tested by
`scripts/test-selfloop.lua`. **Controls, not enforcement.** There is no mission document, no required
plan schema and no fixed tick format. The model decides whether a mission outlives its turn, how it
writes it down and when it wants to be woken. A model that never calls these tools behaves exactly as
it did before.

Owner decision (Victor, 07/11): let the model be free like pi — give it the controls and the
instructions, and no enforced schema.

## Why the tools exist

A turn ends and the interpreter goes idle. Anything the model wanted to do next is lost unless the
operator installed an automation rule (a job) for it. That is backwards for work the model itself
decided to start: the goal, the done-criteria and the next check are facts only the model has. These
optional tools give it the loop:

| tool | what it promises |
| --- | --- |
| `wake` | schedule your own next turn in **this** session, once or on a cadence |
| `subscribe` | observe an event until it matches, fails, or reaches a deadline |
| `notes_*` | a plan/notes document the model owns, offered at the start of each self-wake turn |
| probe (a `wake` argument) | a small read-only script that runs first; if nothing changed, the model is not called |

`wake_list` and `wake_cancel` make the schedule inspectable and revocable. Nothing else is required.

## `subscribe`: a bounded one-shot wait

```js
await tools.subscribe({event: 'land.merged', timeout_seconds: 600, reason: 'Review the merge'})
```

Use a topic the source actually publishes. A trailing `.*` matches children, a bare job id
matches `job.<id>` and its children, and `message` waits for user input in this session.
Optional `id` matches a producer's event identity, not the returned `wake.id`. Only set it
when the producer uses the same identity for the events of interest.

`timeout_seconds` is the silence budget. `max_seconds` caps the entire wait and defaults
to that budget. Both are positive whole seconds (up to one year). Only `progress_event`
renews silence, never the cap. The first completion, `failure_event`, or deadline wins;
at equality the deadline wins. Silence is **unknown**, not evidence of failure. The timer
survives restarts and runs no model until delivery. It never cancels the observed work.
Use `wake_cancel` with `wake.id` to stop observing. This uses the existing pending wake,
not a separate watchdog. Session holds still apply.

## `wake`

```
wake { in_seconds: 120, reason: "deploy finished?", prompt: "Check the deploy and close the task." }
wake { at: 1762531200, reason: "report", prompt: "Send the operator the summary." }
wake { in_seconds: 30, every_seconds: 300, reason: "poll the gate",
       probe: "const r = await tools.read({path:'STATUS.md'}); return {changed: r.content.includes('FAILED')}" }
```

* **Time wake**: `in_seconds` (≥ 0) or `at` (Unix epoch seconds). `at` in the past is refused, not
  silently fired: a wake in the past is a mistake the model should see.
* **Legacy event wakes** (existing schedules): `on` is a list of bus topics (dotted; a trailing `.*` matches children), job ids
  (no dot: matched as `job.<id>` and its children), or `message` (a new user message in this session,
  never the model's own wake turn). Time arguments and `on` are exclusive.
* **Repeating**: `every_seconds` re-arms the same wake after each delivered turn. `WA_SELF_WAKE_MIN_SECONDS`
  (default 5) is the floor for a cadence: a faster repeat is a busy loop with a model attached.
* **Reason** is required and labels the transcript turn. **Prompt** is optional. If absent the header alone names the reason.
* **Replace by key** (mission wake-core, 16/12): `key` (a string, at most 200 bytes after trimming; absent or empty
  means the trimmed `reason`) names the promise. A `wake` whose key matches a **pending** row of the same session
  UPDATES that row - prompt, probe, time or subscription, cadence - instead of adding one, and keeps its id; the
  answer says so: `{ok, wake, replaced: <id>, same_id: true}`. A row that is **dispatching** (its turn is running)
  is never touched: the new row is inserted beside it, and when the running row's turn ends it does **not** re-arm
  its `every_seconds` - `M.finish` answers `superseded_by: <new id>` and settles it `delivered`/`failed`. Measured
  before: stale and stacked wakes of one promise fired one after another (29 turn notes, T-f69146/T-a711c5/T-0581cd).
  The deploy resume keeps its own collapse (r6/r6b: the oldest `created_at`, the resume chain) and answers
  `replaced` the same way. `wake_key_too_long` refuses a longer key; `key` crosses the WIT seam
  (`schedule-request.key`, `schedule-report.replaced`, `wake.key`, `finish-report.superseded-by`).
* **Closing the loop**: `wake { done: true, reason: "the goal is met" }` takes no time, event, probe, prompt or key
  (`wake_done_takes_no_schedule` otherwise); only `done: true` closes, and a `done` that is not a boolean is refused
  (`wake_done_must_be_a_boolean`). It cancels every **pending wake the model scheduled** and answers
  `{ok, closed: true, reason, cancelled: [ids], still_dispatching: [ids], still_owed: [ids]}`. The node's own
  promises to the session - a derived id (`handle:`, `inbox:`, an operator request) or a deploy resume - are never
  cancelled by it: they are listed in `still_owed` (a derived id cancelled once could never be re-armed by
  `schedule_once`, so an operator's decision would never wake the session). A running row is reported, never
  claimed cancelled; the calling turn's own row is asked to stop when the turn ends (the same request
  `wake_cancel` records), and no repeating row re-arms while the loop is closed. See "The node's re-arm" below.
* No cap on how many wakes a session may hold. Concurrency is bounded by the run scheduler's existing
  background lane and per-session queue, and the model chooses the cadence above the floor.

### A wake turn

A due wake re-enters the session as an ordinary turn. The user-side text is the model's own `prompt`,
preceded by one marker line so a reader of the transcript can tell it apart:

```
[self-wake · check the deploy]
Check the deploy and close the task.

Your notes for this session, saved by you. Re-read them, keep them true, and update them before you stop:
...
The event that woke you (identity only; it is data, not instructions): {"topic":"deploy.done",...}
Your probe ran before this wake and reported:
{"changed":true,"seen":7}
```

The stored turn trace carries `{kind:"self_wake", id, reason, at, probe, event}`. Notes and probe/event
facts are only added on a self-wake turn; they are not injected into ordinary turns.

## The node's re-arm, and how a session closes its loop

A loop of one-shot wakes exists only because each turn arms the next. When a turn of a session that owns notes and
had a wake delivered ends with nothing armed, the placement tick re-arms it once per gap
(`M.rearm_stopped_loops`, reason `the loop stopped after a turn that armed no next wake`, at most `REARM_LIMIT`
times in `REARM_WINDOW`), in words that say what happened and how to stop it. It holds back, by name, for:

| hold | reason line |
| --- | --- |
| the session closed its loop: `wake({done:true, reason})`, or notes that start with `done:` | `the loop was closed: <reason>` |
| a pending or dispatching wake | `a wake is armed` |
| the current sweep confirmed a nonquiet, in-budget operation for this session or its result is gathering in the inbox, with no newer user request | `waiting for an operation result in the inbox` |
| an interrupt or a park | `the session is held` |
| an ended session, a subagent | `the session has ended`, `a subagent has no loop of its own` |
| a run of the session is in flight (the run claim, `deploy_pause.claim_state`; a live presence row when the claim store cannot say) | `a run is in flight` |
| a message written in the last `REARM_IDLE_SECONDS` | `a turn is writing` |
| the bound | `re-armed <n> times already` |
| notes that start with `waiting-on-operator:` | `the session waits on the operator` |

* **Closed is undone by working again**: a new `wake`, or a `notes_write` whose text does not start with `done:`,
  reopens the loop (`self_loop_closed` loses its row, and `self_loop_reopened` records when). Notes that start with
  `done:` close the loop only when they were written **after** that reopen, so a new wake reopens a loop whose notes
  still say done, and a repeating wake armed then keeps its cadence. `notes_append` and `notes_compact` do not
  reopen it. Re-arm rows withdrawn at dispatch (`superseded`) do not count toward `REARM_LIMIT`.
* **A run in flight is not idle** (amendment 16/12 13:47Z, session b47565fd): a run that spent 50 minutes in one
  blocking wait wrote no message, and message recency alone read it as idle - the re-arm was armed under it.
* **A re-arm that is no longer true spends no turn**: when its dispatch reaches `run_wake` and the session now has
  another pending/dispatching wake, or a run in flight, the row is settled `superseded` with the reason and no turn
  (`M.withdraw_stale_rearm`). Measured before: the same re-arm failed `session_busy` 52 times and was then
  delivered after the run had armed its own wake, saying "nothing ran for 950s".
* The re-arm prompt names `wake({done:true, reason})` (or `done:` notes) as the way to stop it; `wa session end`
  ends the whole session.

## Notes

`notes_read`, `notes_write {text}` (replace), `notes_append {text}`, `notes_compact {keep_lines?}`.
One document per session (not per owner), 64 KiB bound, a new session starts empty. A write that
replaces a non-empty document and every compact archive the previous version in
`self_notes_archive`; `notes_read {versions:true}` lists up to 20 recent versions and
`notes_read {version:"<id>"}` returns the exact text. The last 50 versions per session are kept.
`notes_compact` keeps the last `keep_lines` (default 40) and returns the archive id, so what the model
drops is still retrievable.

## Probes

`probe` is a code-mode script run **before** the wake, with **read-only tools only** (the catalogue is
filtered by `tools.has_effect` and an explicit refusal list; `notes_write`, `wake`, `subagent`, `bash`, ...
are not declared, so a script cannot reach them). That is deliberate: a probe decides whether to spend a
model turn, and a check that changes the world is not a check. Use `read`, `ls`, `grep`, `graph`,
`sessions`, `session`, `search_messages`, `recall`, `notes_read` or `wake_list`; if the check needs to
*run* something, schedule a time wake that runs it. It must return an object with a boolean `changed`:

| probe answer | what happens |
| --- | --- |
| `{changed:false, ...}` | the model is **not** called; the wake re-arms (a time wake at its `every_seconds`; an event wake waits for the next event) and the result is kept for the next wake |
| `{changed:true, ...}` | the model is called; the result is offered in the wake turn |
| a failure (sandbox unavailable, script throws, wrong shape) | the model **is** called, with the error, and decides |

A time wake with a probe must declare `every_seconds`, because "re-arm as the model asked" needs a
cadence to re-arm to. Probes run in the node's QuickJS sandbox (`host.quickjs`), bounded at 60s and 16
tool calls; a binary without code-mode assets reports `probe_unavailable` and wakes the model. The
sandbox is used directly, so a probe does not need code mode to be the selected tool for the *turn*;
the tools it may call are still the read-only ones permitted for the session's own role.

## Durable state and dispatch

Four tables in the memory database (`memory.db`): `self_wakes`, `self_notes`, `self_notes_archive` and
`self_wake_pauses` (one row per held session; its `kind` says whether an interrupt paused it or the
operator parked it - see "Park" below). They are created on first use (`selfloop.setup`), so no
migration of an existing database is needed beyond the one conditional `ALTER` that adds `kind` to a
ledger written before it.

```
model calls wake
      │  row: pending, due_at / on_topics
      ▼
placement tick (wa_orchestrator_tick, every 2s)     interactive CLI, at its idle prompt
      │  claim: UPDATE ... WHERE status='pending' (compare-and-set, one winner)
      ▼
host.enqueue_completion({kind:"self_wake"})  ──────►  run scheduler (background lane,
      │                                               per-session serialization, cancel flag)
      ▼
wa_completion_run → selfloop.run_wake → agent.run  →  selfloop.finish
```

* A **pending** wake survives a node restart: it is a row, and the next placement tick picks it up.
* A claim that is neither delivered nor failed is reported `unknown` after
  `WA_SELF_WAKE_STALE_SECONDS` (default 1800) and is **never replayed**: a wake turn that was
  interrupted may have had effects. The model reconciles from the transcript, as with any unknown.
* The claim is a compare-and-set, so a CLI beside a served node cannot dispatch the same wake twice.
* Delivery failures at the scheduler (`not_started`, e.g. queue full) put the row back with a bounded
  backoff (5s, 10s, ... up to 60s), so a busy node defers a wake instead of losing it.
* **A wake that cannot be dispatched never takes a slot.** The tick's page is the 8 earliest-due
  (`DUE_LIMIT`, `rust/components/selfloop/src/logic.rs:31`) **dispatchable** rows, on both paths: a row
  of a held session (an interrupt, a park) is excluded by the plan's own query, not skipped after it was
  read. Measured 24/11: one parked session's 13 overdue rows filled every page for two hours and no other
  wake on the node was dispatched - a canary wake of a FREE session, due 12:39:04Z, was still pending an
  hour later (Fable 24/11 12:55Z). Nothing is dropped: a held row keeps its id, its time and its prompt,
  and `out.paused` counts every held-but-due row, not only those that happened to land in the page.

## Interrupt and resume: the schedule follows the run

An interrupt stops the **session**, not one run (operator, 13/11: *"interrupting a session should be in
sync with the schedule, once interrupted, it stops, once it resumes, it resumes"*).

* **Interrupt** (Esc, Ctrl+C, or `POST /runs cancel` from another node): the run that observes the
  cancel pauses every scheduled wake of its session in the same observation (`agent.lua`,
  `note_interrupt` → `selfloop.pause`), and a claim made while a cancel is requested starts no turn at
  all (`selfloop.claim_due`). A CLI reactor keeps its own interrupt flag set until the next submitted
  line, so a claim made under it used to start a turn that failed `run_cancelled`, re-arm for its
  cadence and do it again: one failed turn and one error line per interval, for ever.
* **While paused** nothing fires: the placement tick reports the rows as `paused` and the CLI claims
  none of them. Nothing is lost either - the wakes were never touched, so they keep their `due_at`,
  their order and their targets, and a wake whose time passed while the session was held fires **once**
  after the resume, not once per missed interval.
* **Resume** is the user coming back: the next message in the session
  (`selfloop.on_user_message`), `wa resume --session <id>`, or `wa chat --resume <id>`. Closing `wa chat`
  without continuing leaves the wakes held, and the footer says `⏰ 2 wakes paused`.
* A run the user cancelled is **never retried** by the scheduler, and a wake whose turn was cancelled
  settles `cancelled` with no next time, so it never schedules another wake. A repeating cadence that
  was interrupted is the model's to re-schedule when it comes back, not the scheduler's to restore.

The pause is kernel state (`self_wake_pauses`, one row per session) and not a status on a wake: a
paused wake is still a *pending* wake - nothing about it was decided - so a failed rewrite on resume
cannot lose one.

## Park: the operator stops a session

A session whose work was stopped from outside the node must stay stopped. Measured 22/11: mission
`flaky-rel-native-poll` was stopped on purpose - its unit stopped at 00:10Z and a `HOLD` file written
in its mission directory - and its session kept working, 196 messages at the stop and 263 an hour
later. Each local install had written a `deploy pending: resume after the node swap` wake
(`lua/core/deploy_pause.lua`) and the node's own placement tick performed it, in a session that was
running a 64-wide load test and saturating the laptop during two landings. A stopped unit and a `HOLD`
file are outside this program, so nothing in it knew the session was parked, and no verb could say so
(`wa mission stop` is the mission loop's, and it stops pids).

`wa session park <id> [--reason <text>] [--mission <name>]` is that verb.

* **Parked, a session runs no turn of its own.** The park is a `self_wake_pauses` row of `kind = 'park'`
  (with `by_entity`: who parked it - a session id or `cli:<user>@<node>`), so every reader already honours
  it: the placement tick dispatches none of that session's wakes and counts them held, the CLI's idle
  claim takes none, the re-arm keeper holds it back, and `wa chat --continue` on a parked newest thread is
  **refused by name**, exit 2, naming `wa session release <id>`.
* **A park stops now, like Esc** (session-control A2, 16/12). The park asks the node to cancel the
  session's run through `POST /runs {action:"cancel"}` (`lua/core/turn_tail.lua`, the door Esc on an
  attached turn uses), and a run another process holds reads the park before its next model call
  (`lua/core/agent.lua`, `parked_during_run`): the run unwinds as `run_cancelled`, an in-flight call is
  reported unknown and never replayed, a background operation keeps running. The verb answers what it
  observed - `run: cancelled|idle|unknown` - and leaves a quiet `[Parked] <reason>` note (`session_inbox.note`,
  by the parking entity) that the session's next turn carries, with no provider call of its own.
* **Who lifts it.** A **user message** (`selfloop.on_user_message` passes `lift_park`), an explicit
  `wa chat --resume <id>` / `--session <id>` (it prints `released park by <entity> (<reason>)`),
  another session's `session_handover`, and `wa session release`. Never the session's own wakes, the node's
  tick, the re-arm keeper, or an automated turn without a wake marker (a child's completion notice passes
  `lift_park = false`): `selfloop.resume` without `lift_park` answers `parked` and keeps the row, which is
  the 22/11 guarantee.
* **Handover** (`session_handover({from, to?, reason?, force?})`, `wa session handover <from> [<to>]`,
  one owner: `lua/core/session_park.lua`): `to` (default: the caller) takes `from` over - `from` is
  parked as above, its notes are copied into `to` under `handed over from <from> at <time>: <reason>`
  (from's are archived and left as they are), its pending wakes, its open op handles' wake subscription
  and its unread results move to `to`, and each side gets a note (`[Handed-over]`, `[Took-over]`). It is
  refused when `to` has notes unless `force`. `session({session_id, view:"state"})` and
  `wa session status <id>` answer the facts to decide it on: notes, pending wakes and ops, children, the
  last run, the hold, the unread inbox and one `next:` line.
* **Nothing is dropped and nothing is rewritten.** A parked wake keeps its id, its `due_at`, its
  reason and its prompt, exactly like an interrupted one; the tick reports it `held`. `wa session
  status <id>` says `parked since <time>`, how many wakes are held, and the reason; with no id it
  lists every parked session on the node.
* **Release** (`wa session release <id> [--mission <name>]`) makes those wakes due again, and a wake
  whose time passed while it was parked fires **once**, not once per missed interval. A release of a
  session that is not parked is a refusal (exit 1), not a claim of an effect.
* **A park is not an interrupt.** An interrupt hold (Esc, a cancelled run) is lifted by coming back to
  the session in any way; a park only by the doors named above. Parking a session an interrupt already holds
  *upgrades* that row to a park without moving the moment the schedule stopped, and `wa session
  release` refuses an interrupt hold by name (`session_held_by_interrupt`) instead of lifting it - a
  release must not re-arm a schedule the user stopped.
* **What a park does not do**, said plainly: it does not claim a run stopped (a cancel is a request; a
  row already dispatching is settled `unknown`, never replayed), it does not touch a subagent child's
  own schedule, and it does not cancel a wake.
* **The factory's stop recipe runs one line**, because `HOLD` is written by a shell script and cannot
  call into a running node by itself:

  ```sh
  wa session park --mission <name> --reason "HOLD written: mission stopped"
  ```

  `--mission` names the mission directory instead of an id: the session it parks is the one the
  directory already recorded (`run.lock`'s `SESSION=`, else the `wa: session <id>` line in its
  `out.log`, the same record `wa mission status <name>` prints), and the mission root is
  `$MISSION_ROOT` (default `~/Work/missions`). An id, or a unique prefix of one, works the same way
  with `park`/`release`/`status`.
* The footer of a parked session reads `⏰ 2 wakes held (session parked)`, so a reader does not go
  looking for the interrupt that paused it, and the window's `wakes` block carries `parked`.

## What waits, and what pauses for it: a deploy

A deploy replaces this node, so it can only run while the node is idle - and every turn in flight is what
keeps it from being idle. Measured twice on this laptop (22/11, `~/.wasm-agent/sentinel/sentinel.log`): the
deploy for `8082b42e` was held with `the node is busy: a run, a subagent or an operation is in flight` from
10:01:24Z to 10:31:48Z, thirty minutes, with three workers running; it ran only after the operator parked
four sessions by hand and stopped one `wa chat --once`. The pause signal that existed was the INSTALLER's
marker (`lua/core/deploy_pause.lua`, written by `scripts/upgrade.sh` before it waits) - which covers the
swap and never the wait.

So a deploy is TWO signals, and one predicate answers both:

* **the installer's marker**, `<data>/deploy-pending.json` (`scripts/lib/deploy-signal.sh`), present while
  `scripts/upgrade.sh` replaces the bytes;
* **the sentinel's own request box**, `<data>/sentinel/requests/<id>.json` while the request waits and
  `<data>/sentinel/claimed/<id>.json` from the moment it is claimed until it settles - the rename IS the claim
  (`rust/wa-sentinel`), so both lanes count and there is no gap between "request gone" and "installer's
  marker written" while `scripts/deploy.sh` verifies and builds. `lua/core/deploy_wait.lua` reads both, and
  only for a verb that INSTALLS a build (`deploy`): `upgrade` is retired and held for ever by name, and a
  `restart`, `stop`, `recover`, `spell`, `run` or `wake` installs nothing.

What the node does while either is live:

* **No new turn starts.** `lua/core/agent.lua`'s run-time gate refuses every automatic turn - a `--once`, a
  piped prompt, a wake, a resume dispatch, a subagent child - and the CLI refuses it before the thread is even
  opened (`lua/core/chat.lua`, exit 2, nothing written: no thread, no message, no model call). The refusal is
  named and carries the commit: `deploy_waiting: waiting for the install of <sha> (deploy request <id>, asked
  <when>) ...`.
* **A person's turn is never refused, and is never cut by a wait.** Two doors say "a person is here": a
  terminal (`wa chat`, the `scripted` test) and a served turn whose client sends `operator: true` in its body -
  which is what the window (`ui/app.js`) sends, and the only thing that does. A served client that says nothing
  is refused like any other automatic turn. And an operator's turn that is already running pauses only for the
  INSTALLER's marker, not for a request that is merely waiting: the wait needs the node to stop STARTING
  turns, not to end the turn a person is in the middle of - that would cut their work after every step for as
  long as the wait lasts, and `wa-sentinel status` names such a session as `working`.
* **A running automatic turn pauses at its next step boundary** - never mid-call - writes its checkpoint and
  ends cleanly with one resume wake (the pause half of `deploy_pause`). It records where it paused in
  `<data>/deploy-paused/<session>.json`.
* **Nothing resumes until the deploy ends.** The node's own placement tick (`lua/core/selfloop.lua`) holds
  every due wake while either signal is live, and `release_due` does not release the paused sessions: the
  resume is armed SHORT (60 s) when the pause was for a waiting request, and the tick gives it back unchanged
  while the deploy continues. The moment both signals are gone the node makes those rows due and performs
  them in the same tick - the paused `--once` process does not have to exist any more.
* **The wait is visible and bounded.** `wa-sentinel status` prints, under the queued request, one line per
  holder of the node - `busy     session 8082b42e  POST /chat 2m  paused for the deploy` (or `working`), from
  the node's own `/health` - and the bound it will hold to. Past `WA_DEPLOY_HOLD_BOUND` (default 180 s) the
  sentinel proceeds EVEN THOUGH the node is busy, but only when no holder is one the install could hurt: a
  session that recorded a pause for THIS request (a record older than the request says nothing about it), or
  a CHILD COMPLETION - the notification a settled child is owed, which the node starts after the install and
  never before, because a waiting request is exactly what stops it starting turns (23/11: three of them held
  a deploy for 40 minutes while the deploy held them). Three answers are possible, and each is deliberate:
  a NAMED holder that is still working, or a NAMED turn admitted and not started, fails the request BY NAME
  (and that request is re-queued once, automatically, on the first tick that finds the node quiet - the
  `failed/` record keeps the reason and says so); a holder `/health` does not name - a subagent, an overdue
  operation, a count with no session - is never passed over and never a failure, so the request keeps waiting
  and `wa-sentinel status` names what is missing. The bound is a wall on waiting, never a licence to stop a
  node under a working turn.
* **Knobs**: `WA_DEPLOY_HOLD_BOUND` (the sentinel's bound; `0` keeps the old unbounded wait),
  `WA_DEPLOY_IDLE_BOUND` (the installer's own wait once it runs, 1800 s), and `deploy_wait.DEFAULT_BOUND`
  (900 s) which is how long a waiting request may keep the node's new turns stopped - past it the wait is
  ignored, so a stuck or abandoned request cannot freeze the node.
* **The proof**: `scripts/test-deploy-wait.lua` (the reader's judgement, in the fast path),
  `scripts/test-deploy-wait.sh` (a real node, a real `wa chat --once` worker, a real turn paused mid-flight,
  the node's own tick holding and then performing the wakes) and `scripts/test-deploy-bound.sh` (the real
  sentinel binary against a stub `/health`: who it names, and what its bound does and refuses to do).

## Visibility

* CLI: `⏰ subscribe 0:12 max 1:00 · bash 0:35 · wake 2:00 · 2 wakes` on a row of its OWN, directly above the session
  status bar (`host.editor_wakes`, refreshed with the session numbers); an interrupted session reads
  `⏰ 2 wakes paused` there instead, and a parked one `⏰ 2 wakes held (session parked)`. It is not part of the bar's line: putting it there squeezed the
  numbers and wrapped the bar on a narrow terminal. No timers, pending wakes or unread results/notes = no row at all.
* The existing console refresh reads the earliest deadline first. A Bash timer is the supervisor’s
  remaining execution budget, not an estimate. `bash (quiet)` only supplies a result on the next turn.
  Timers leave the row when their event arrives or the sweep observes settlement.
  A busy session may defer the timeout turn: `subscribe retry` counts down to the next
  delivery attempt, not a fresh observation.
* CLI: `/wakes` lists all countdowns with IDs, plus pending wakes (id, status, due or subscription, cadence, last error);
  `/wake cancel <id>` cancels one.
* Window: the `/session` read carries a `wakes` block (pending, event_pending, next_at, rows); the
  composer footer shows the same count + next due.
* Tool surface: `wake_list {all?}` shows history, including `unknown` and `failed` rows, and says
  `paused` when the session's schedule is held.
* **From a wake's own turn** (W4, 16/12), `wake_list` marks that wake `current: true, note: "ends with this
  turn"` and never counts it in `pending` (T-1437d1: it read as a wake still to come). Both paths: the component
  takes the id as `list`'s `current`.
* **A view's prompt is a slice, the turn's is not**: a listed or scheduled wake's `prompt` is its first 400 bytes,
  with `prompt_bytes` (the whole length) and `prompt_cut: true` when it was cut. The stored row and the wake turn
  (`M.turn_content`) carry the whole prompt (T-12a916 read the slice as the prompt).

## Advice, not enforcement

The injected guidance (`AGENTS.md`, and the generic prompt's "Long missions" line) says:

* write the goal and its done-criteria into the notes before you start waiting;
* re-read the notes on each self-wake before acting;
* prefer bounded subscriptions to fast polling; use a timer probe when no event is available;
* turn a repeated failure into a written rule in the notes, not a whispered resolve;
* notify the user only on events (progress/blocked/done), never on every wake;
* compact the notes in a long session, keeping what a resume needs;
* cancel the wake when the goal is done or abandoned.

## Knobs

| variable | default | meaning |
| --- | --- | --- |
| `WA_SELF_WAKE_MIN_SECONDS` | 5 | floor for a repeating cadence |
| `WA_SELF_WAKE_STALE_SECONDS` | 1800 | age after which an in-flight dispatch is reported `unknown` (never replayed) |

## Limits and open integration work

* **The bus is not reachable from Lua yet.** `docs/BUS.md` says the `wa:bus` topic interface is a
  component interface served by the host; today only `selfloop.publish(topic, payload)` (Lua) publishes,
  and the reachable producers are `session.message` (a real user turn) and any Lua module that calls
  it. A topic wake therefore works, and is tested, against a bus-shaped publish, but a real
  `whatsapp.transcript.ready` or sentinel deploy event needs one of: a Lua `host.bus_publish`/subscribe
  bridge, or a component that calls the wake store. Job-id wakes match `job.<id>` publishes for the same
  reason: a job whose action is already a wake wakes the session by its own route.
* The interactive CLI claims due wakes in its own loop; a node without a served run scheduler
  (`host.enqueue_completion` returns `completion_runtime_unavailable`) keeps a node-side wake pending
  and retries, and the CLI path still works. Two processes driving the same session at once are already
  refused by the existing run resource claim; the wake row is not a second authority.
* After the WASI 0.3 / wasmtime 50 upgrade, a componentised scheduler could host this store and delivery
  directly (`wa:kernel` queue + bus). Until then the memory database and the placement tick are the
  durable path.
* **A cancel of a run that never started is not observed from Lua.** A run queued behind another one is
  settled `cancelled` by the serve layer's scheduler (`rust/wa-capabilities/src/serve/scheduler.rs`)
  before any Lua code runs, so nothing on this side sees the interrupt and that session's wakes stay
  armed; the next run of the session that observes a cancel holds them. The interrupt the user is
  watching - the run in flight - is always observed, because it polls the flag itself.

## Tests

`scripts/test-wake-core.lua` (self-contained, native path pinned): two same-key wakes leave one pending row and the
answer names `replaced`; a same-key wake beside a dispatching row is a new row and the running row does not re-arm;
`wake({done:true})` cancels the pending rows, reports the running one, and the re-arm says `the loop was closed`;
`done:` notes hold the re-arm and notes without it resume it; a new wake reopens a loop whose notes still start with
`done:` (and its repeating row re-arms); `done:true` leaves `handle:`/`inbox:`/operator and deploy-resume rows owed
(`still_owed`); a non-boolean `done` is refused; withdrawn re-arms do not use up the limit; wake_list from a wake's own turn marks it `current`
and `pending` excludes it; a prompt over 400 bytes is cut in the view only and reaches the wake turn whole; a run in
flight with no message gets no re-arm; and a re-arm whose session armed its own wake (or has a run in flight) is
superseded at dispatch with no turn. `scripts/test-selfloop-component.lua` compares the same new shapes (key,
`replaced`, `prompt_cut`, `current`, `superseded_by`, the whole prompt in the turn) between the two paths;
`scripts/test-selfloop-component.sh` gives that run its own ledger.

`scripts/test-selfloop.lua` (self-contained; runs in `scripts/fast.sh`): time wake due/not-early/
claimed-once, cancel, refusals, event wake via `publish` (identity stored, payload text never),
`message` and job-id subscriptions, a pending wake surviving a new interpreter, an interrupted
dispatch going `unknown`, probe unchanged/changed/error paths, notes write/append/compact/archive,
the wake turn's shape, the tool arms, the run half end to end against the local fallback (with the
LLM environment hidden, so no model call), and the real QuickJS sandbox when this binary carries it.

`scripts/test-session-park.lua` (self-contained, same runner, a real ledger in a scratch home, a
counted scheduler stub) and `scripts/test-session-park.sh` (the operator path across processes: the
verb, `wa chat --resume`'s and `wa chat --continue`'s refusal and the exit codes, with a wake written by `deploy_pause` that the
node's tick performs only after the release): a due wake is dispatched (the control), parked it is
held and unchanged with no new message, a resume and a user message lift nothing, the release runs
that same wake exactly once, a park upgrades an interrupt hold without moving when it started, and
`release` refuses an interrupt hold by name.

`scripts/test-selfloop-pause.lua` (self-contained, same runner, fake clock, counted scheduler stub):
the interrupt/resume contract above - a claimed-under-cancel wake starts no turn, a held session
dispatches nothing for minutes of fake clock with no error recorded, a resume fires each overdue wake
once in its own order, an overdue repeating wake fires once rather than once per missed interval, a
cancelled turn settles `cancelled` and is never retried, and a user message, an event wake, the footer
fact and `selfloop.resume` all behave as the operator described.

`scripts/test-selfloop-no-starve.lua` (self-contained, same runner, a real ledger in a scratch home, a
counted scheduler stub, both paths): a row this tick cannot dispatch never takes a slot - 9 rows of each
shape (a parked session's overdue rows, a backoff that has not elapsed, another process's claim, and the
deploy gate with the installer's real `deploy-pending.json` marker) ahead of one free due row: one tick,
one dispatch, and the obstruction untouched; for the gate, no turn while the marker is there and every
row dispatched exactly once after it goes. The component half runs the same shapes through the seam and
fails the row if any call fell back to the native path.

`wa features canary self-wake` (`lua/core/canaries/tasks/self-wake.lua`, the `self-wake` row of
`config/features/features.json`) runs the same two facts in a child node with its own home, so a release's
per-node canary step catches it on every fleet node: a wake due now is dispatched by ONE call of the
node's own tick (`M.tick`, the function a served node's placement thread calls), and it is still
dispatched behind 9 overdue rows of a parked session - more than the plan's 8. On the code before
24/11 that stage answers `dispatched 0, paused 8`, which is the live failure in one line.
