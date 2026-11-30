# amend-finds-every-live-worker

Brief: amend answered "no session ... running or recorded" for a worker that WAS running
(speed-board-gets-a-binary, 23/11 07:55Z). Commits: 004c6e4f (the change and its tests), 8b3952fe
(docs/MISSIONS.md), this report.

## 1. The brief's premises, re-measured

| premise in the brief | measured |
| --- | --- |
| "Check whether `node_presence()` compares against the WORKTREE path only" | **Wrong.** It compares the mission dir AND its worktree, both resolved: `scripts/mission.sh:307-335` (`mdir=$(cd "$1" && pwd -P)`, `wtdir=$(cd "$2" && pwd -P)`, then `case $cwd in "$mdir"|"$mdir"/*|"$wtdir"|"$wtdir"/*)`). |
| the worker's shape (run.sh, cwd = the mission dir, no run.lock, prompt starting `priority: N`, err.log without a session line) is what amend misses | **Wrong on the current base.** Reproduced on a scratch node in exactly that shape - `run.sh` with launch.sh's own lines (`M=<mission>; cd $M; wa chat --once "$(cat $M/prompt.md)" >> out.log 2>> err.log`), started with the operator home as cwd as a systemd unit does, prompt.md's first line `priority: 1` - and `bash scripts/mission.sh amend factoryfirst <file>` answered `mission: amendment 2026-11-24T00:51:22Z queued for run 480ba15e-... (session ea51b8ce-..., receipt 764d98e0-..., the node says queued)`. Run twice: once with a `wa serve` in that node (as this laptop has one) and once without; identical answer. |
| the presence row's pid, and its cwd | **Confirmed**, and that is the route that answers: the node's `session_presence` row named the `wa chat` process run.sh started, `/proc/<pid>/cwd` = the mission dir (not the worktree). |
| "a title match can't single out the mission" | **Confirmed, and by design**: `priority: 1` is 11 characters and the title lookup requires 20 or more (`scripts/mission.sh:1020`), which is exactly what stops one `priority: 1` session from matching another mission's. For a factory brief the title route is dead - that is correct, not the bug. |
| the run.lock and err.log routes | empty during a first turn by construction (the factory writes no run.lock; the CLI prints `wa: session <id> ok` when the turn ENDS). |

So the miss was not the shape: with the shape reproduced, one lookup is left that can answer, and
the 07:55Z sentence comes from one branch only - reached when `node_presence` prints no writer row
it can place. The read that decides it is `sqlite3 -readonly <node>/memory.db` on `session_presence`,
and amend discarded its reason (`2>/dev/null` plus a herestring), so an unreadable store and a
mission nobody works in produced the same sentence. That is the defect this round fixes.

**What I could not verify.** The exact trigger of that one read on 23/11 07:55Z is not recoverable
from what is left: I may not read the operator's `~/.wasm-agent/memory.db` (this node refuses bash
reads of it: `secret_path_denied`), the session's process is long gone, and the user journal for
04:40-05:10 local holds no memory/db line (only the mission's own `graph_db_*` repairs, which are a
different file). Three candidates remain unnamed: a store busy at that instant, a store being
replaced by a repair, or a presence row the node had not written yet. What IS measured is that amend
turned "I could not read" into "no session is running", and that is what the new test reproduces on
the base (section 3).

## 2. What the change does, by commit

All in 004c6e4f (`git show 004c6e4f -- scripts/mission.sh`):

- **`presence_rows()`** - the presence read is retried (`MISSION_PRESENCE_READ_TRIES`, default 3, one
  second apart) with `-cmd '.timeout 2000'`, so a busy or momentarily replaced store is a wait, not
  a verdict; when it still cannot be made, its reason travels to the caller as a
  `! cannot-tell <why>` line on stdout (`scripts/mission.sh:270-295`).
- **`amend_session()`** - prints the reason it could not decide as that same marker line after the
  session id (`scripts/mission.sh:1011-1057`). It travels on stdout because `amend_session` is called
  in `$( )`: a variable set inside a command substitution never reaches the caller (round 5's lesson,
  met again here and written down in the function's own comment).
- **`cmd_amend()`** - reads that answer as id + reason and, when no session could be named, refuses by
  name with the reason and with the worker it can still see with no store at all: `dir_workers()`
  (`scripts/mission.sh:395-418`) reads `/proc` for a process whose cwd is the mission dir or its
  worktree and whose command is a `wa`, and prints its pid and command. That fact is never used to
  PICK a session (a title is not an identity, and two workers share `priority: 1`); the text stays in
  the brief under its stamp and `amend.log` records `undelivered - - cannot_tell_session`, so the same
  command delivers that same stamp once the node answers, not a second one.
- **The honest refusal is kept**: `mission: <stamp> is in <brief>, but no session of this mission is
  running or recorded, so nothing was delivered` is still the answer when every read answered and
  none named a session (measured: a staged mission with no worker still gets it, and the existing
  check for it still passes).

## 3. Tests

`scripts/test-mission-amend.mjs` - the row wired at `scripts/fast.sh:1223`
(`WA_BIN="$bin" check mission-amend node scripts/test-mission-amend.mjs`), four new sections:

- **8** the factory shape, amended during its FIRST turn: `run.sh` (launch.sh's own lines), `wa` from a
  PATH shim as the factory finds it, prompt.md's first line `priority: 1`, no `run.lock`, no session
  line in err.log; the assertions take the worker's pid from `/proc/<run.sh pid>/task/<pid>/children`
  and the session from the node's presence row for that pid, then require `queued for run` with a
  receipt.
- **9** a node store that cannot be read (`MISSION_NODE_HOME` at a directory with no store,
  `MISSION_PRESENCE_READ_TRIES=2`): the refusal must carry the store, the attempt count and the
  worker's pid, and must NOT say "no session ... running or recorded".
- **10** the same command, store readable again, delivers that same stamp "without appending it
  again", and the brief carries one heading for it.
- **11** the worker is live and the node's presence row for it is deleted: the refusal names the
  worker and its pid and says why no session is named; nothing is delivered; `amend.log` keeps
  `undelivered - - cannot_tell_session`.

Measured: **59 checks pass** on this branch (`node scripts/test-mission-amend.mjs`, 10-20 s), twice: once on the
build this session started with, and again after the 22:18 install of wa v0d8657e5 -- 59 checks, rc=0 -- because
the row drives the installed CLI (`WA_BIN`) and not a stale one.
**On the base (`bd37681f`, a separate worktree with only my test file copied in) the same file fails**
at section 9 with the incident's own words:

    mission amend: FAILED after 47 checks: a node store that cannot be read is never reported as
    "no session of this mission is running or recorded": 1 mission: 2026-11-24T01:14:21Z is in
    .../factoryfirst/brief.md, but no session of this mission is running or recorded, so nothing
    was delivered

Section 8 passes on the base too, which is the honest reading of section 1: the factory shape was
already found; what was missing is the honesty of the answer when the store does not answer.

## 4. Rows run, and what did not run

Run singly, in this order (single rows, `WA_TEST_ROOT=/home/victor/tmp/amendprobe`):

| row | verdict |
| --- | --- |
| `bash scripts/test-mission.sh` | rc=0 |
| `bash scripts/test-mission-verb.sh` | rc=0 |
| `node scripts/test-mission-amend.mjs` | 59 checks passed, rc=0 |
| `node scripts/test-mission-amend-resume.mjs` | 29 checks passed, rc=0 |

Not run, per the suite rule: `scripts/fast.sh` in full, `scripts/test.sh`, `scripts/preflight.sh`.
No Lua row corresponds to the files touched (`scripts/mission.sh`, `scripts/test-mission-amend.mjs`,
`docs/MISSIONS.md`), so there was no narrowed `WA_FAST_ROWS` set to name; the four rows above are the
files' own rows, and every `check` line of a narrowed run would have re-run exactly them.

## 5. Texts to approve (verbatim)

New operator-facing strings, in the order they appear in the code:

1. `mission: a worker IS working in $M (pid ${where%%$'\t'*}: ${where#*$'\t'}), but the node does not name the session that would carry the note to it, so nothing was delivered`
2. `mission: no session of this mission is named, and whether a worker is running cannot be told, so nothing was delivered`
3. `mission: why: $why`
4. `mission: $stamp is in $brief and is not appended twice - run this command again once the node answers (wa sessions, wa steer <session> --status), and it delivers this same stamp`

The reasons carried by 3:

5. `$db is missing or unreadable, after $attempt attempt(s) - so which process serves which session cannot be told`
6. `$db could not be queried for session_presence (<sqlite answer>), after $attempt attempt(s) - so which process serves which session cannot be told`
7. `no sqlite3 on PATH, so $db and its session_presence rows cannot be read`
8. `the node answered nothing to 'wa sessions 100', so which sessions exist cannot be told`
9. `the node's presence read failed and gave no reason`
10. `the node records no session for that process`
11. `the node's own record of which process serves which session answered nothing`

Unchanged on purpose (an existing check asserts it): `mission: $stamp is in $brief, but no session of
this mission is running or recorded, so nothing was delivered`.

## 6. Proposal - FACTORY.md (not written)

> **Amend right after a launch.** `bash scripts/mission.sh amend <name> <file>` reaches a worker in its
> first turn: the session is the node's own `session_presence` row for the process the mission's
> `run.sh` started, so nothing needs to be in `err.log` yet. The command answers with the run's receipt
> (`queued for run <run> (session <id>, receipt <id>)`); if it answers `why: ...`, the node's store
> could not be read at that moment, and running the command again delivers the same stamp - it is not
> appended twice. A launch that amends itself at minute one no longer costs the worker a whole turn.

## 7. Proposal - HANDOVER.md (not written)

> **When amend says it cannot tell.** `no session of this mission is named, and whether a worker is
> running cannot be told` is not the same answer as `no session of this mission is running or
> recorded`: the first means a read did not answer (the `why:` line names the store and the sqlite
> answer), the second means every read answered and nothing is running. Look for `a worker IS working
> in <mission dir> (pid N: wa chat ...)` in between: if it is there, a worker is alive and the node has
> no session row for it - do not start a second launch (that is two writers in one worktree); run
> `wa sessions` and the same amend command again first.

## 8. Factory scripts

None needed. `launch.sh`, `start.sh`, `run.sh` and `worker-gate.sh` are unchanged and unedited by this
change; nothing was installed and `installed.txt` was not touched.
