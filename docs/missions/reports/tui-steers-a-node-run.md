# tui-steers-a-node-run

A line typed at the terminal while the node runs the session's turn is delivered to that turn, instead of
starting a second run that can only be refused.

## What was measured (Victor, 04/12, session `ebc21add`)

| time (-03) | fact |
|---|---|
| 07:46:34 | the agent ended its turn after scheduling a wake |
| 07:46:42 | the wake fired; its turn ran on the node (run `516145b8`) and held the session's run claim |
| 07:47-07:50 | two lines typed at the prompt each answered `run_failed: resource_refused - the session's run claim was held by another live run ... resource_busy` |

The session was working the whole time. The reader could not talk to it, and the screen read as a crash.

## Cause

`lua/core/chat.lua` `turn()` always started a local run. Steering a turn in flight existed only for a turn
this CLI process runs itself (`agent.steer`, at the round boundary). For a turn another process runs, the
durable inbox already existed (`lua/core/steering.lua`, the door `wa steer`), and the prompt did not use it.

## Change

- `steering.live_target(owner, session)`: the run in flight, by the ledger's liveness rule (the serving
  process's presence heartbeat), read without writing a verdict. `control` settles a run it judges dead
  (`unknown`, notes `deferred`); a reader pressing Enter must not be able to do that to another process's run.
- `chat.live_foreign_run(session, owner)`: that run, when its boot is not this process's.
- `chat.steer_live_run(session, owner, line, images)`: queues the line for that run, pinned to its run id.
- `turn()` asks first, for a reader only. When the note is accepted it draws one line and starts no run:
  `sent to the turn the node is running (run 516145b8): it reads this at its next round`.
- A start that is still refused for a held claim (the wake fired between the check and the start) keeps the
  line as the session's next turn, the rule a scripted caller already had (`keep_refused_message`).
- A scripted run (`--once`, piped stdin) is unchanged: same refusal, same exit codes.

## Known limit

`session_presence` holds one row per session and `agent.new` overwrites it. A second terminal opened on the
session AFTER the node's run began takes the row, and the node's run can then no longer be shown live: the line
is not steered, the start is refused as before, and the line is kept as the session's next turn. Measured on the
live ledger 04/12 08:05 (-03): run `959fcd31` active with one boot, presence row carrying another. The same
row is why `wa steer --status` from a shell can mark a live run `unknown`. Not fixed here.

## Not in this change

- The attached tail (`lua/core/turn_tail.lua`) still draws only a provider pause and a model call. Tool rows of
  a node-run turn still arrive through `catch_up`, as finished rows.
- `/status` printing nothing during a node-run turn was seen in the same screenshot and was not investigated.

## Row

`scripts/test-tui-steers-a-node-run.lua` (29 checks, hermetic). It fails on the base at its first check
(`chat.lua has the door`).

## How to test it by hand

1. In `wa`, ask for something that ends with a self-wake a few seconds out.
2. When the wake's turn is running, type a line and press Enter.
3. Expected: the `sent to the turn the node is running` line, no red `resource_refused`, and the line appears
   in the transcript as a user row when the run reaches its next round.
