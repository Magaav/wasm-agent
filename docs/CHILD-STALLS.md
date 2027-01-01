# Local child supervision — shadow calibration

Read execution on native running status or the node health live-child list. All times
are monotonic milliseconds within this generation. The last 32 completed phases
carry names and durations only. The ten-second native sampler never contacts a
model, changes a lifetime budget, kills or resubmits. Pauses are outside sampling;
process loss remains the existing unknown/lease recovery and completion path,
not evidence to retry. A blocked shared task mutex can delay sampling.

Focused replay: cargo test --manifest-path rust/Cargo.toml -p wa-capabilities --lib subagents::execution

Aligned-clock results (seconds from last progress, add <10s sampling jitter absent contention):

* Frozen agent 70, unknown 310, endless retries 310, idle body 190 at default read timeout,
  deadline 3600 build 3610, default 120 response 130, extended 132 response 150.
* provider.lua documents a073ee85: 720s/three failures. Injected at equal intervals
  with a 120s response deadline: stalled at 130. Intervals are assumed, not trace data.
  For 100c54ab's 200k context a 90s flat threshold would flag the synthetic 130s
  prefill; only the extended budget makes this an in-budget control (below).
  No false positives in four simulated controls
  (prefill, 7100s build and wait with 7200s limits, reasoning every 120s).
* Recommend testing two missed samples after explicit deadlines, 60s only in
  agent code, 300s for unknown or repeated failure. These are hypotheses. No field
  false-positive estimate. Collect representative local timings including quiet builds,
  non-streaming providers and long waits before enabling; tune against tail latencies.

## O2 shadow replay (no delivery enabled)

Run the focused replay above with filter `subagents::` to include the manager
fixtures. These are monotonic virtual times, not wall-clock service guarantees.

* `scripts/test-stream-cut-recovery.lua` mocks the HTTP boundary at 200k
  estimated tokens. Lua asks for 132 s but emits `execution_attempt.timeout_ms`
  of 120000 by default or 132000 with a 180 s process cap, matching the
  minimum in `host.rs::agent_for_stream`. The cap is for response headers,
  not a measured time to first token or a bound on the entire request.
  `prefill_response_budgets` replays those markers. With uninterrupted
  silence and aligned samples, expect suspect/stalled at 120/130 s or
  140/150 s respectively. This assumes no timeout return, retry or progress
  before sampling. A reply at 130 s is synthetic, not a recorded latency;
  under the default cap the silent case is a fault injection, not a healthy
  control. The mock does not time the transport.
* Replayed the 7 and 16 ms broken-pipe durations from `provider.lua` (23e10898)
  back to back, then injected a successful 350 s request with 360 s budget.
  The old rule (two failures plus age of **progress**) would have stalled at
  310 s. The revised rule stayed healthy. Also replayed the 218 s queue wait
  in [ledger #7](LANDING-QUEUE.md) against an injected 220 s wait budget.
  These are measured durations, not a contiguous production trace. Including
  the four controls above, **0/6** simulated healthy phases stalled.
* Count actual failures spanning 300 s, then require a fresh failure on a
  later sample to confirm. Failures every 100 s: suspect at 300 s, stalled
  at 400 s; every 10 s: 300/310 s. Quiet samples cannot confirm a retry
  loop. A wait breaks the sequence. Only genuine progress clears a confirmed
  episode. Two different attempts missing one deadline apiece no longer
  combine. Recommend retaining two misses of the **same** deadline, and
  keeping 60/300 s provisional until field data is available.
* Blocked unlimited runner: unknown phase suspect/stalled at 300/310 s,
  no cancellation; paused runner excluded, resume has a fresh generation.
  On Linux the recovery fixture probes an exited process. A dead host cannot
  run its sampler: foreign unfinished records read `unknown` on recovery,
  never as a live stall. Durable `lost` remains a separate lease decision
  (`child_state.lua`, normally 120 s lease plus reader delay, no bounded
  delay without a reader). Neither PID absence nor silence authorizes replay.

## Delivery (experimental, off by default)

Only after calibration, opt the master into WASM_AGENT_CHILD_STALLED=1 with
completion wakes enabled. Remove it or set 0 to roll back to observation. The
switch is checked again before a turn; it cannot recall a turn already running.
No self-wake schedule or worker timeout is created. Only existing local watched
children of eligible master sessions participate. The normal completion is still owed.

Inspect /health wakes.child_stalled (latest 32 unresolved batches, parent session,
state, run id, parent_blocked) and wakes.published_age_ms. A parent held by a run,
pause, park or unreadable session claim stays ready. Native admission checks
`kind=child_stalled` under the scheduler lock: even a newly reserved writer
returns `session_busy` without queueing a second run. A stuck admitted turn stays
accepted/running. The notice is automation, not a new reader task. Inspect
the parent before intervening; never replay an unknown wake. The child_completions
ledger retains incident: keys per child/generation/episode and stall: batch rows.
Each batch holds at most 32 incidents. Each episode can notify once; recovery
rearms notification without a lifetime cap on the child. Across restart
only unclaimed work is eligible after live validation. Interrupted handoffs become
unknown. Missing live proof suppresses delivery, including on boot replacement.
Tests use a real scratch ledger and simulated scheduler, not a live model or rollout.
