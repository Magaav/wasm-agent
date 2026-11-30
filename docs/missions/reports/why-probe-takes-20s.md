# why-probe-takes-20s

Branch `change/why-probe-takes-20s`, base `e832e152`. The 20 s was not the peer: it was the relay's
attach hold, paid by a probe child that is killed before it can read the answer.

## What was measured first (base, one turn, no fleet call)

Every number below comes from the real `wa` binary against a stub rendezvous/relay on 127.0.0.1 that
behaves as `rust/wa-rendezvous/src/rendezvous.rs` does: `/lookup` carries `relay_attached`, and
`/relay/send` to a node that is **not attached** is held for `ATTACH_HOLD = 20 s` before it answers
`504 node_not_attached`. Nothing here touches the live fleet (rule 13).

| case | base |
|---|---|
| peer with no endpoint, **attached**, answers in 1 s over the relay | child exits **1285 ms**, prints `{"capabilities":["bash","read"],"reason":"asked"}` |
| peer with no endpoint, **not** relay-attached | child posts `/relay/send` at **256 ms**, held 20 s, retries: **60 s** total and no answer. Killed by the parent at `PROBE_DEADLINE_S = 20` |
| peer whose advertised endpoint accepts and never answers | child blocked in `host.http` at **40 s** and still running (read timeout is 180 s in a child; nothing narrows it) |
| `nodes.list{wait_s=0.5, keep_running=true}` (the tools path), not-attached peer, cold home | `call1 reason=probe_pending`, `call2 reason=probe_pending` - the column never fills |
| the same, attached peer answering in 100 ms | `call1 reason=asked` with capabilities, 741 ms |

Two facts outside this file make the second row fatal, and neither is the peer:

* `ATTACH_HOLD = 20 s` and `SEND_WAIT = 45 s` (`rust/wa-rendezvous/src/rendezvous.rs:32,36`), chosen by
  `is_attached` (`:96`) - a node that has not polled within `ATTACH_WINDOW = 40 s` gets the 20 s hold;
* `M.RELAY_ATTEMPTS = 3` (`lua/core/nodes.lua`), and the 60 s `RELAY_DEADLINE_SECONDS` is only checked
  BETWEEN attempts, so a not-attached peer costs 20, then 40, then 60 s.

So the answer to the brief's question - "whether the hold is the relay attach (`nodes.reachable`) rather
than the peer" - is yes: the child is held in the relay attach, and the peer never sees the call. The
parent kills the child at the same 20 s the relay would have answered at, so the child has **never**
printed a byte, and every call inside that deadline joins it: `nodes()` is not late by one call, it is
empty for ever in that window.

## The fix (commit `b6dcac37`)

* `lua/core/nodes.lua` `ask_capabilities` asks `M.reachable` **before any transport** when the peer
  advertises no endpoint, and a peer the rendezvous reports as **not** attached is answered
  `not_attached` by name in one `/lookup` (~10 ms) instead of after a hold nobody can afford. Unknown
  stays unknown: `M.reachable` answers `nil` for an older rendezvous or a failed lookup and the relay is
  then tried exactly as before. `lua/core/federation.lua` has skipped peers on this same fact since 30/10;
  this is the same rule on the probe path.
* `M.request(node, path, body, headers, limits)` takes an optional per-call limit: the probe ask uses
  **one** relay attempt instead of three, so a caller with a 20 s life of its own cannot be made to spend
  three holds it does not have. Every other caller passes nothing and keeps the fleet-wide policy.
* `M.peer_capabilities` threads its `opts` through, so the in-process fallback can carry the same limit.

Measured after the fix, same stub, a fresh home per mode:

| case | after |
|---|---|
| `wa nodes probe <peer>`, not-attached peer | **311 ms**, `{"reason":"not_attached"}`, `/relay/send` **never** posted |
| `nodes.list{wait_s=0.5, keep_running=true}`, cold home | `call1 reason=not_attached` in 538 ms, `call2` the same, relay never posted |
| attached peer answering in 100 ms | `call1 reason=asked` with capabilities, 741 ms (unchanged) |

## The test

`scripts/test-nodes-probe-not-attached.sh` - the real binary against the stub rendezvous/relay, two
phases: (a) `wa nodes probe <peer>` itself answers `not_attached` in under 5 s, and (b) the two bounded
asks a turn makes in one process, from a cold home, carry the reason on the FIRST ask. Both phases
assert the relay was **never** asked (an allow-list: the one route that cannot work is not used, rather
than used and timed out). Fixtures: `scripts/lib/nodes-probe-not-attached-stub.mjs` (the hold is real -
20 s, then 504) and `scripts/lib/nodes-probe-not-attached-asks.lua` (the tools path, `probe = true`,
with the scratch-home guard).

Wired in scripts/test.sh (gate_run) and scripts/fast.sh (`check nodes-probe-not-attached`).

On the base, in a separate worktree of `e832e152` with only the three test files copied in:
`test-nodes-probe-not-attached: the probe child printed no answer (exit 124, 25004 ms)` - it fails on
the cause, not on a string.

On the branch: `test-nodes-probe-not-attached: ok (a peer the rendezvous reports as not attached is
named in 311 ms, the relay was never asked, and a cold turn's first ask carries the reason)`.

## What is NOT fixed, and is measured

* **A peer whose advertised endpoint accepts and never answers.** The child is blocked in `host.http`
  with no bound of its own: `agent_for_call` narrows the read by `subagents::remaining_budget()`
  (`rust/wa-capabilities/src/host.rs:463-474`), which is nil in a process child, so the read timeout is
the 180 s default while the parent kills the child at 20 s. The Lua fix cannot interrupt a call inside
  `host.http`. Proposal (rust/, not in this branch): let `host.operation start` carry a per-child HTTP
  budget, or set `WASM_AGENT_HTTP_READ_TIMEOUT` for probe children at the launch site, so a silent
  endpoint costs the child the probe's own budget and it can print a named reason.
* **A peer that needs about a second to answer.** The tools path waits `ANSWER_S = 0.5 s`
  (`lua/core/tools.lua:2617`), so measured against a stub peer that answers in 1000 ms: `call1
  reason=probe_pending`, and the answer is there on a later call once the child settles. That bound is
  deliberate (22/11: a turn's first model call must start inside a second) and is not changed here. The
  cold-window fix that would remove it is warm-starting the lease from the prefetch the chat already
  runs at idle (`lua/core/idle_reads.lua`, one child per `M.MAX_AGE = 60 s` that today collects the
  views with `live_capabilities = false`): it would have the answers on disk before the model asks. Not
  done here - it is a different mechanism from the one this brief measured.
* I did **not** run anything against the live fleet, so I cannot say which of the two holds (attach or a
  silent endpoint) the 22/11 peer on avell actually hit; both are reproduced and only the first is
  fixed. The next measurement on a live window is `wa nodes probe <peer>` with the peer's
  `relay_attached` in the same breath - the row's stub is the same shape.

## Rows

Narrowed run (`flock -o ~/Work/missions/.suite.lock env WA_FAST_ROWS=/tmp/rows-wp20.txt
WA_BIN=<this tree's binary> bash scripts/fast.sh`): the 19 Lua rows that load `lua/core/nodes.lua`
(nodes-*, network-*, remote-*, federation, roster-sample-quick, stt-role, mesh-{gate,trust,roster-admission},
whatsapp-finds-owner), plus every contract check the runner always executes - including this row.

Result: **147 checks, 146 ok, 1 failed, 0 skipped** (660 s, binary
`m-refusals-that-help/release/wa`, tree commit `b6dcac37`). This row is among them:
`fast: nodes-probe-not-attached ok (1273ms)`.

The one failure is **not this branch's**: `check-esc-stops-pty` - a timing row that judges "Esc ends the
run at once" against a budget that scales with the machine's run-queue load (`120 ms per unit of load`):
`bash: 694 ms by the node stamps (limit 516 ms at load 4.3)`. It is the row whose own header records the
same shape on 23/11 in main-health ("bash 1041 ms ... at load ~10 were reported as this row going red").
Re-run alone on the same tree and binary right after, at load 9.19: `esc-stops pty: 18 ok, 0 failed`. No
part of that path (chat input, stream, provider headers, subagent) is touched by this diff, which is
`lua/core/nodes.lua`'s request/ask paths and nothing else.

## Texts to approve (model- and operator-facing)

1. `not_attached` - a new value of `capabilities_reason` in the `nodes` tool's answer. It means: the
   rendezvous reports that this peer is not polling the relay right now, so nothing was sent to it; it
   re-attaches on its next poll, and the next ask re-reads that fact.

No other string changed: the field names, the existing reasons and the tool's own note are untouched,
so no prompt or `docs/HOST.md` text moved.

## Premises from the brief that were re-measured

* "one `wa nodes probe <peer>` child took the whole `PROBE_DEADLINE_S`" - it took MORE: 60 s of relay
  holds, so it never answered at all rather than answering late.
* "whether the hold is the relay attach (`nodes.reachable`) rather than the peer" - it is the attach
  hold; `M.reachable` already knew the answer and nothing on the probe path asked it.
* "a peer that answers a signed `federation` call in ~1 s" - could not be reproduced here (no fleet
  call is allowed from this branch). What IS shown is that the fan-out itself is not the cost: the same
  child against a peer that answers in 1 s takes 1.285 s and returns `asked`.
