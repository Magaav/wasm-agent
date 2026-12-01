# body-timeout-never-ends-a-run - report

Mission: "run_failed: provider_error ... timeout: receive body" ended Victor's turns mid-run (01/12: ten rows in
six sessions, none in the five days before). Branch `change/body-timeout-never-ends-a-run`, base origin/main,
worktree /home/victor/Work/missions/body-timeout-never-ends-a-run/wt. Commits are local; nothing was pushed.

## Amendments acted on
- **2026-12-01T12:56:02Z** - "build items 1 and 2 first, item 3 as its own commit; your checks are NOT held".
  Acted on: the two items were built and committed in that order, and the narrow ship-check was run after them.
- **2026-12-01T13:06:51Z** - "commit items 1 and 2 now; do NOT use git stash; prove the base with
  `git checkout origin/main -- <the two files>`". Acted on: no stash was used anywhere. Item 1 was committed
  first, then item 2. The base proof for item 1 is done the other way round and is stronger for a test that
  cannot compile against the base's signature: the base's own agent construction is executed inside the
  current tree (row `the_base_wiring_cuts_a_talking_body_at_its_first_response_deadline`). See "Not done".
- **2026-12-01T13:07:34Z** - "one nit: silent_body_uses_idle_timeout carries #[test] twice". Acted on: fixed
  before the commit.

## The commits
1. `1b3c46b55` **provider-stream: the first-response deadline bounds the headers only; a body names the bound
   that ended it** - item 1 (Rust: host.rs, http_transport.rs) and the rows for items 1 and 4.
2. `60c3adc5e` **provider-retry: a body that goes quiet mid-answer is retried until it comes back, unbounded
   while it stays a stall** - item 2 (Lua: provider.lua, agent.lua) and its row.
3. item 3 (the codeact boxes) - see "Item 3" below.

## Item 1 - the bound that fired, and the fix

**The bound.** `http_stream` -> `stream_completion_inner` -> `agent_for_stream` copied the FIRST-RESPONSE
deadline into the body: `read = read.min(first_response_seconds)`, then
`build_config_with(url, body, respond)` -> `.timeout_recv_body(Some(body))`. ureq 3.4.2's `timeout_recv_body`
is a TOTAL for the whole body ("max total duration for receiving the response body, not restarted for each
read"), not a per-read bound - the finding 947a31327 (29/11) fixed, but only on the SSE path (`http_sse` ->
`stream_agent`). The OpenAI-shaped chat-completions path kept it.

**Why 96-120 s.** `provider.first_response_seconds(context_tokens)` = 90 s + 1 s per 4k tokens of context over
32k, capped at 300 (`FIRST_RESPONSE_BASE_SECONDS`, `FIRST_RESPONSE_TOKENS_PER_SECOND`). The measured gaps
between the previous row and the failure - 96, 101, 102, 104, 111, 111, 111, 114, 120 - are exactly that formula
for contexts between ~52k and ~152k tokens. The tenth case (182 s) is not explained by the formula below the
300 s cap; it needs ~400k tokens of context, so either that session's context was that large or the gap
includes the turn's own work before the call. I did not re-read the live rows to settle it: **this node's secret
guard refuses the store to a tool** (`secret_path_denied` on ~/.wasm-agent/memory.db), so the arithmetic match
against the code is the evidence, not a fresh reading of the ten rows.
The idle read (WASM_AGENT_HTTP_READ_TIMEOUT, 180 s) and the header wait (120 s) were not the bound - which is
why nine of ten died below 180 s.

**The fix.** `stream_completion_inner` now reads over `http_transport::stream_agent`, the same shutdown-aware
transport http_sse uses: `timeout_recv_body(None)`, an idle bound per read after the headers (180 s), and ONE
total - the request's own deadline (a new fifth-argument `"seconds"`, http_sse's own 3600 s default, narrowed
by a subagent's remaining budget). `agent_for_stream` returns `(Agent, StreamControl)` and sets no body total
at all; `agent_for_call` stays for `host.http`, which reads a whole body and is not a stream.
A static row (`no_streaming_path_hands_ureq_a_total_for_the_body`) refuses `timeout_recv_body` / `build_config`
inside `agent_for_stream`, `stream_completion_inner` and `http_sse`, so the total cannot come back one call
site at a time.

**Law 6, tools tell the truth.** The failure now names the phase, the bound, its size and the owner:
```
timeout: receive body (provider_body_stalled: no bytes for 180 s, the idle bound, after 111.3 s of the request;
the request is bounded by a total of 3600 s from http_stream(seconds=3600), and nothing that was cut off was executed)
timeout: global (the request's own deadline of 111 s from http_stream(seconds=111) narrowed by a subagent's
remaining budget expired after 111 s)
```
`provider_body_stalled` does not contain `provider_stalled`, so a quiet body can never be read as a lost
response.

## Item 2 - the retry rule

The class matched the generic transient text ("timeout"), but `M.transient_retries()` is OPT-IN and returns 0
unless WASM_AGENT_PROVIDER_RETRIES is set: the loop's condition `transient_attempt < transient_limit` was false
at once, so one attempt of 111 s and the run ended - the measured "no provider_retry between" of session
e2a41f9a. `M.is_response_timeout` (the bounded one-replay class) wants the literal "receive response" and did
not match.

Now (Victor's rule, 01/12): `M.is_body_timeout` is its own class, and its budget
(`M.body_timeout_retries`) is **unbounded** by default, bounded only by name
(WASM_AGENT_PROVIDER_BODY_RETRIES) or off (WASM_AGENT_PROVIDER_RETRIES=0). The backoff is 1, 2, 4, 8, 16, 30 s
jittered, capped at 30 s. It joins the EXISTING transient loop as its own bucket - one question, one owner, the
same step re-asked, one visible status line per replay - and `repeats_are_a_wall` refuses to bound it by
repetition (an identical stall is exactly what a hanging provider looks like). A bound that is spent says so:
`[the body stalled again after N replay(s) of the same request]`.
A request whose OWN deadline expires in the body is not a stall (`M.is_request_deadline`): the budget it spent
is gone, so re-asking would spend it twice; it keeps its own name in the failure.

**Partial work.** A body stall never completes a tool call (the host only completes decisions on a stream that
reached its end), so no partial call can run, and the re-ask carries the same messages - the row asserts the
same message count and the same last message on both attempts. Text already streamed to the reader is streamed
again on the replay; the status line says the same question is being asked again, so the reader is not lied to.

## Item 3 - the duplicate answer on a replay (FIXED, proved in a pty) and the codeact boxes (REPORTED, NOT FIXED)

### 3a. The reader was handed the same answer twice (FIXED - amendment 13:35Z)

Item 2 makes a quiet body a replay, and the first attempt may already have streamed visible text. A terminal
cannot unprint what a reader has read, so "the same text twice" had to be resolved by the view, not by hoping:

- `lua/core/cli_view.lua` now handles `{type = "replay"}`: it closes the stream it was painting (writing what it
  held, once), then - only when there WAS text - prints one muted line: *"<reason> - the text above was cut off;
  the same question is being asked again"*. Nothing is reprinted and nothing is unlabelled; the blocks of the
  calls that already ran are untouched, because they are committed rows and not that stream.
- `lua/core/agent.lua` emits that event right before it re-asks a body-stalled step, so the mark exists exactly
  where the replay happens.
- `scripts/test-body-stall-replay-view.lua` (new, 11 checks) drives the real view with the real events: a tool
  block is drawn, an answer streams and is cut, the replay arrives, the answer streams again. It asserts the
  order a reader reads (partial, ONE mark, the answer that stands), that a second replay marks again, that a
  stall with nothing streamed marks nothing (a line about text the reader never saw is a lie), and that the
  earlier tool block and its output are still on screen after the replay.
- `scripts/test-cli-view.lua` still passes (570 checks), so the new event did not disturb the layout rows.

PROVED IN A PTY (amendment 13:35Z). `scripts/test-body-stall-replay-pty.mjs` drives the REAL binary in a
private tmux pty against a local SSE fixture that plays the provider: request 1 answers a `run` tool call (so a
code block is on screen before the stall), request 2 streams `the answer that was cut` and then goes SILENT with
the socket open, request 3 is the same question answered in full. The child runs with
`WASM_AGENT_HTTP_READ_TIMEOUT=2` - the product's 180 s idle bound, made two seconds so the row costs seconds
instead of minutes, and it is the same bound that ended the measured runs. 10 checks, green (`RC=0`), and the
pane it read was:

```
Running your script · 0.0s · run 1 · step 1
const a = await tools.bash({ command: 'seq 1 3' });
return { seq: a };
  ✓ bash · 163ms
    1
    2
    3
⏺ {"seq":"1\n2\n3"}
Thinking · 2.1s · run 1 · step 1

the answer that was cut
! the provider went quiet mid-answer (...lua/core/provider.lua:199…)
↻ the provider went quiet mid-answer - the text above was cut off; the same question is being asked
  again

the answer that was whole
2 rounds · 1 tool · 5.4s
```

What that proves, in the amendment's own words: the cut text appears ONCE, one muted line says it was cut off and
that the same question is being asked again, the real answer follows the mark, and the code block of the step
that already ran (the script, its `✓ bash` row, its `1 2 3` output and its result row) is still there. The row is
wired into `scripts/fast.sh` beside `run-live-pty` (`check body-stall-replay-pty`), so it is a witness and not an
orphan. The `! ` line above the mark is the existing status notice for a retry, not a second mark - the mark's own
text is counted once.

That run also shows the whole class fix end to end: the transport's idle bound fired at 2 s, the run said the
body went quiet, the same question was asked again, and the answer arrived - no `run_failed`, no lost turn.

### 3b. The run's code boxes vanishing after run_failed (NOT FIXED)

I did not reproduce it, therefore I did not change the failure path. What I looked at, and why it is not a
one-file guess:

- `lua/core/cli_view.lua:3264 METHODS:failed(problem, opts)` is the one path every failed run takes. It calls
  `self:clear(); self:flush_call()` and then writes the red "Error:" line. The CANCEL branch a few lines above
  it carries the precedent and the lesson: "WHAT ALREADY STREAMED STAYS (change/esc-stops-now, item 2) - a stop
  used to run straight into clear(), which throws the half-written answer away" - the cancel path now does
  `delta_reset() / flow_end() / commentary_flush()` BEFORE `clear()`, and the failure path does none of them.
- `METHODS:clear()` (`cli_view.lua:2219`) returns early on a boxed screen, so it does not itself wipe the
  transcript area; whatever drops the run boxes happens in the live-row/block bookkeeping (or in the browser
  view's own transcript), which is exactly what a pty run would have to show.
- The measurement the mission asks for (a pty, a scratch provider that fails after two run boxes, the two
  boxes still on screen and the failure line under them) needs a built node in a pty and a stub provider
  inside the CLI. It is not a change I can land unmeasured, and this window was spent on items 1 and 2, which
  are the class fix Victor asked for ("this breaks totally wa").

Proposed brief for it: measure with a pty (`scripts/test-run-live-pty.mjs` and `scripts/test-run-block-pty.mjs`
are the closest harnesses), write the failing shape down first (which layout - boxed screen or inline; does the
hole appear at the moment of failure or at the next redraw), and only then change `METHODS:failed` - most
likely by giving it the same "keep what already streamed" treatment the cancel branch got, if the measurement
shows the boxes are live rows.

## Rows

Ran here (cargo test -p wa-capabilities --lib, and the Lua rows against the installed node with this tree's Lua
root):
```
cargo test -p wa-capabilities --lib -- stream_body_bound_tests streaming_timeout_tests tls_anchor_tests
  14 passed; 0 failed
  host::stream_body_bound_tests::a_talking_body_outlives_its_first_response_deadline            ok
  host::stream_body_bound_tests::the_base_wiring_cuts_a_talking_body_at_its_first_response_deadline ok
  host::stream_body_bound_tests::a_stream_that_talks_inside_its_request_deadline_finishes        ok
  host::stream_body_bound_tests::no_streaming_path_hands_ureq_a_total_for_the_body               ok
  http_transport::streaming_timeout_tests::{healthy_stream_outlives_header_timeout,
    without_the_marker_a_silent_body_has_no_idle_bound, silent_headers_still_timeout,
    silent_body_uses_idle_timeout, talking_body_still_obeys_total_deadline,
    a_request_deadline_that_expires_names_its_own_owner}                                         ok
  host::tls_anchor_tests::{four}                                                                 ok

scripts/test-provider-body-stall-retry.lua        ok provider-body-stall-retry: 30 checks
scripts/test-provider-stall-replay.lua            ok provider-stall-replay: 35 checks
scripts/test-provider-timeout-recovery.lua        provider connect-timeout recovery ok (15 checks)
scripts/test-provider-rate-limit-recovery.lua     provider rate-limit recovery ok (51 checks)
scripts/test-provider-connection-abort-recovery.lua provider connection abort recovery ok (32 checks)
scripts/test-cancel-not-retry.lua                 ok cancel-not-retry: 15 checks, 0 failed
scripts/test-empty-reply.lua                      empty reply ok (51 checks)
scripts/test-network-outage-recovery.lua          network outage recovery ok (34 checks)
scripts/test-provider-stall.lua                   ok provider-stall: 17 checks
scripts/test-no-silent-stops.lua                  ok no-silent-stops: 154 checks
```

**Fails on the base (item 4).** Two rows pin the base's behaviour:
- `a_talking_body_outlives_its_first_response_deadline` is the row the fix exists for. On the base it cannot
  even compile (agent_for_stream took two arguments there), which is why the base is proved by executing its
  own construction instead;
- `the_base_wiring_cuts_a_talking_body_at_its_first_response_deadline` reproduces the base's EXACT agent
  (`read = min(read, 1)` -> `build_config_with(url, read, respond)` -> `ureq::Agent`) against the same
  talking stream and asserts it dies with "receive body" before the end. It passes here and describes the base.
- Lua: `scripts/test-provider-body-stall-retry.lua`'s "the generic opt-in transient bucket does not claim it"
  and "a request whose own deadline expired is named, not retried" rows are new classes; on the base the first
  one is false (is_transient returns true) and body_timeout_retries does not exist.

## Narrow ship-check (run after items 1 and 2 were committed)

`bash scripts/ship-check.sh --plan` -> `plan narrow 105 row(s)`; `bash scripts/ship-check.sh` -> **green in 1128 s,
exit 0**:

```
ship-check: 105 Lua row(s) + core rows, 17 of 182 checks for 4 changed path(s)
fast: lua 136/136 passed (63 excluded: scripts/fast-path.exclude)
fast: 1 named skip(s) inside passing rows: scripts/test-cli-view.lua: 1 skip(s), first: reserve agreement: no
  WASM_AGENT_MODEL_LIMITS fixture (test.sh runs this file again with one)
fast: rust - no crate touched
FLAKY esc-stops-pty: red in the pool, green run alone - counted as passed
fast result ok (154 checks, 0 failed, 0 skipped)
fast path ok (155 checks, 0 skipped, 780s)
ship-check: green in 1128s
```

Two things to read carefully in that log, neither of them green-by-luck:

- **`fast: rust - no crate touched`.** The Rust change was NOT re-run by cargo in this ship-check:
  `scripts/lib/rust-reach.mjs` maps a changed crate to the Lua files that call what its hunks define, and the
  plan then selected Lua rows. The Rust rows were run by hand (14 passed, above) and must be counted from
  there, not from the ship-check's "no crate touched" line.
- **esc-stops-pty** was red in the parallel pool and green when re-run alone: the runner classifies it FLAKY and
  counts it as passed, and says so on its own line. Not this branch's change (it never touches the view in item
  1 or 2), and not sent as an independent review - self-review only.

## The queue's refusal: scripts/test-bash-field-parity.lua (amendment 14:01Z) - NOT REPRODUCED, nothing
## in item 2 reaches it

The queue refused 60c3adc5e because `scripts/test-bash-field-parity.lua` was red twice on this branch merged with
main 81611d2af2f9 and green twice on main. Its four failures were the `timeout_seconds` field:

```
FAIL timeout_seconds: the peer route answers deadline_exceeded: {..."error":"operation_supervisor_overdue"...}
FAIL timeout_seconds: the adopted route answers deadline_exceeded: {..."adopted":true,...still running...}
FAIL timeout_seconds: the peer route has the same effect as the local one (error:deadline_exceeded vs
  error:operation_supervisor_overdue)
FAIL timeout_seconds: the adopted route has the same effect as the local one
```

**ITEM 2 DOES NOT RECLASSIFY THAT TIMEOUT.** The classification my commit adds (`is_body_timeout`,
`body_timeout_retries`, the in-run bucket) is only ever reached from `provider.complete_with` — the model call.
This row never loads `lua/core/provider.lua` or `lua/core/agent.lua` at all: it calls `tools.dispatch` and
`wa_peer_dispatch` directly and compares the answer the OPERATION MANAGER gives. The two codes it compares are
produced in Rust: `deadline_exceeded` by the caller's deadline, `operation_supervisor_overdue` by the record's own
flag — `wa-operation/src/lib.rs:1140`: `overdue = !settled && elapsed > deadline + CLEANUP_MS`, and
`CLEANUP_MS = 1000` (`lib.rs:253`). For `timeout_seconds = 1` those two land 1 s apart, so the row's answer
depends on when its poll falls. That is a race in the row/tool, not a class my diff can reach.

**MEASURED HERE, the row alone, every configuration I could build (this node, sequential unless it says so):**

| run | Lua root | binary | result |
|---|---|---|---|
| MINE #1, #2 | this branch's tree (60c3adc5e + the uncommitted replay view) | this tree's release build | 69 checks, **0 failed** (both) |
| BASE #1, #2 | `origin/main` versions of provider.lua/agent.lua/cli_view.lua, same tree | same binary | 69 checks, **0 failed** (both) |
| MERGE #1..#3 | main 81611d2af2f9 + this branch merged (temp worktree) | the same binary (see below) | 69 checks, **0 failed** (all three) |
| MAIN-LUA under load #1, #2 | main's provider.lua/agent.lua in the merged worktree, 6 busy loops running | same binary | 69 checks, **0 failed** (both) |
| 8 AT ONCE: 4 with this branch's Lua, 4 with main's | merged worktree | same binary | 69 checks, **0 failed** in all eight |

How the base/Lua swap was done: `git show origin/main:lua/core/<file> > lua/core/<file>` with my copies saved
outside the tree first (no `git stash`, per amendment 13:06Z), then restored; the merged tree was a
`git worktree add /tmp/wa-merge-wt 81611d2af2f9` + `git merge change/body-timeout-never-ends-a-run` (merge commit
405cf5a05), removed afterwards.

**WHAT IS NOT PROVED.** The merged-tree runs used this tree's release binary, NOT one built from the merged tree:
`cargo build --release --offline` in a plain worktree fails at wa-capabilities' custom build command (the
code-mode assets are a `scripts/fast.sh` step), and the failure left `target/release/wa` untouched — which also
means the merged build I believed I had made had in fact failed and my runs never used main's newer Rust. So a
main-side RUST difference is not excluded by these measurements; a Lua difference is. `wa --version` prints the
node's recorded tree (42cf4aa92), not the binary's, so it cannot be used to tell two builds apart.

**WHERE THE FOUR REDS MOST LIKELY CAME FROM.** Load and a 1 s race: the queue's run at 10:53Z was inside a
full fast suite (136 rows in parallel plus builds); my 8-concurrent-copies and 6-burner runs did not reproduce
it, so this is a hypothesis with a mechanism and no reproduction, not a proven cause. I did not change the row
and did not invent a fix commit: making that row accept two names for one effect would hide a real parity
difference between the local and the peer route. If it recurs, the row's `timeout_seconds` case needs its own
mission (a deterministic timeout: a longer `timeout_seconds` or an effect that cannot be run past its own
supervisor flag), not a change here.

## Not done / not verified
- **The ten live rows were not re-read.** The store is refused to a tool on this node (`secret_path_denied`),
  so which of the ten cases was a talking stream and which a silent body is inferred from the arithmetic
  (both are cut at the same total by ureq's timeout_recv_body, so the distinction does not change the fix).
- **No end-to-end turn against a scratch provider was run.** The transport rows drive the real transport
  against a real loopback chunked server, and the Lua rows drive the real agent with the provider stubbed; a
  full `wa run` against a slow local provider was not attempted in this window.
- **`host.http` keeps its whole-body bound** (`agent_for_call`: min(read, remaining budget)). It is a
  non-streaming read, not a provider stream, so item 2's rule ("a stream that is still talking") does not cover
  it; a slow non-streaming body longer than 180 s still dies with "receive body" there. Named here rather than
  changed quietly.
- **The 182 s case** is not explained by the first-response formula (see above).
- The Lua rows were run against the installed node binary (v0.1.3, 30/11) with this tree's Lua root, because
  these rows stub the provider boundary; the Rust change is covered by the cargo rows. The narrow ship-check
  runs them all through a binary built from this tree - its result is below.
