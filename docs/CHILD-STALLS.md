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
  deadline 3600 build 3610, adaptive 132 response 150.
* provider.lua documents a073ee85: 720s/three failures. Injected at equal intervals
  with a 120s response deadline: stalled at 130. Intervals are assumed, not trace data.
  For 100c54ab's 200k context a 90s flat threshold would flag the synthetic 130s
  prefill; adaptive 132 does not. No false positives in four simulated controls
  (prefill, 7100s build and wait with 7200s limits, reasoning every 120s).
* Recommend testing two missed samples after explicit deadlines, 60s only in
  agent code, 300s for unknown or repeated failure. These are hypotheses. No field
  false-positive estimate. Collect representative local timings including quiet builds,
  non-streaming providers and long waits before enabling; tune against tail latencies.

## Delivery (experimental, off by default)

Only after calibration, opt the master into WASM_AGENT_CHILD_STALLED=1 with
completion wakes enabled. Remove it or set 0 to roll back to observation. The
switch is checked again before a turn; it cannot recall a turn already running.
No self-wake schedule or worker timeout is created. Only existing local watched
children of eligible master sessions participate. The normal completion is still owed.

Inspect /health wakes.child_stalled (latest 32 unresolved batches, parent session,
state, run id, parent_blocked) and wakes.published_age_ms. A parent held by a run,
pause or park stays ready; a queued or stuck turn stays accepted/running. Inspect
the parent before intervening; never replay an unknown wake. The child_completions
ledger retains incident: keys per child/generation/episode and stall: batch rows.
Each batch holds at most 32 incidents. Each episode can notify once; recovery
rearms notification without a lifetime cap on the child. Across restart
only unclaimed work is eligible after live validation. Interrupted handoffs become
unknown. Missing live proof suppresses delivery, including on boot replacement.
Tests use a real scratch ledger and simulated scheduler, not a live model or rollout.
