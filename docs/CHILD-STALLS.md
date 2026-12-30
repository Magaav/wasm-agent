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
