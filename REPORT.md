# prove-request-parses-first

Fable 02/12 16:10Z (freeze exception, small branch). Branch `change/prove-request-parses-first`, base `origin/main`
30f6efa2b. Commits: `10df312a1` (the gate), `87f465420` (symlinks are not source), plus this report.

## The place a worker asks for its proof, found from the code

- `scripts/mission.sh:1581` `cmd_prove()` - the verb a worker runs last; `scripts/mission.sh:1614`
  `node "$repo/scripts/landing-queue.mjs" prove ...` is the request itself. It has no checks of its own.
- `scripts/landing-queue.mjs` `commandProve()` is the prove-request path. It resolved the branch, found the worktree,
  refused a dirty tree, took a prove slot, merged `origin/main` into the branch, ran the ship check and recorded the
  proof. Nothing in it parsed a byte of the branch's own code.

## What changed

| where | what |
|---|---|
| `scripts/parse-check.mjs` (new, 254 lines) | THE ONE OWNER of "does this parse": the diff set, the reading from the commit, the list of parsers, the line a failure names. `parseChanged()`, `doesNotParseLine()`, and a CLI for an operator. |
| `scripts/landing-queue.mjs:1752` (gate), `:1744-1771` (comment and refusal) | `prove` asks the owner BEFORE a prove slot, BEFORE the merge of `origin/main` and before any ship check, and refuses `refused(does_not_parse: <file>:<line>)` (exit 75, code `does_not_parse`) with nothing merged, proven, enqueued or pushed. |
| `scripts/landing-queue.mjs:41,348-350` | the queue IMPORTS the owner, and `scripts/parse-check.mjs` is added to `QUEUE_CODE`, so a waiter that re-executes on origin/main's queue code gets the file it imports (a snapshot without it would not start). |
| `scripts/test-landing-queue-prove.mjs:45-100` | the rows of this mission, in the prove row (the row that owns prove). |
| `docs/LANDING-QUEUE.md` | the prove section says the parse gate exists, in what order, and what a failure answers. |

One owner, one list of parsers: the queue imports `parseChanged()` from `scripts/parse-check.mjs`; there is no second
list anywhere (the hand script `~/Work/missions/parse-pass.sh` is retired by this branch and was not copied).

## What is judged, and by which parser (and why that one)

Every file of `git diff --name-only --diff-filter=AM <base>...<branch>`, READ FROM THE COMMIT (`git show <branch>:<f>`)
and never from a worktree, written into a scratch directory:

| extension | parser | why |
|---|---|---|
| `.lua` | `luac5.4 -p` | the host vendors Lua 5.4 (`rust/wa-host-support/vendor/lua/lua.h`: 5.4.8), so a file 5.4 cannot load is a file the program cannot run. **This node's `/usr/bin/luac` is 5.5.1** and is deliberately NOT used: judging a 5.4 tree with a 5.5 grammar is a false answer in both directions. The parser is resolved by asking each candidate its version (`luac5.4`, `lua5.4`, `luac`, `lua`; only `Lua 5.4*` qualifies). |
| `.sh` | `bash -n` | the tree's own shell. |
| `.mjs` `.cjs` `.js` | `node --check` | the tree has no root `package.json`, so `.js` is CommonJS and `--check` judges it as the runtime would. |
| `.json` | `JSON.parse` (a child node, so V8 names the line) | the reader the queue and the tree use. |
| anything else | not judged | a parser is a claim about a language; this file makes only claims it can check. |
| symlink (mode 120000) | skipped, counted | git keeps a link's target as its blob, so "parsing" it would judge a path string. |

A failure answers `refused(does_not_parse: <file>:<line>)`, then the parser's own words, then how many files were
judged with which parsers and in how long, then "Nothing was merged, proven, enqueued or pushed: fix the file, commit
it, and prove again."

## Rows (scratch repo: the queue fixture, `scripts/lib/landing-queue-fixture.mjs`)

Added to the row that owns prove (`check landing-queue-prove node scripts/test-landing-queue-prove.mjs`, scripts/fast.sh:1363).
Each refusal case is a real fixture branch that ADDS a file its own parser rejects AND carries the stub ship check, so
the only thing between it and a proof is the parse gate; each asserts the refusal line, that the branch tip is
unchanged (nothing merged), that no ship check ran (its runs file stays empty) and that no proof row names the branch.

| row | result |
|---|---|
| `change/parse-lua` adds `lua/core/broken.lua` (a `"` string with a real newline in it - the incident's shape) | `ok - ... refused as refused(does_not_parse: lua/core/broken.lua:2)` |
| `change/parse-sh` adds `scripts/broken.sh` | `ok - ... refused as refused(does_not_parse: scripts/broken.sh:<line>)` (`bash -n` names the line; it is asserted as a number) |
| `change/parse-mjs` adds `scripts/broken.mjs` | `ok - ... refused as refused(does_not_parse: scripts/broken.mjs:1)` |
| `change/parse-json` adds `scripts/broken.json` | `ok - ... refused as refused(does_not_parse: scripts/broken.json:3)` |
| each of the four | `ok - ...and nothing was merged, queued or proven for change/parse-<x>` |
| `change/parse-green` adds a `.lua` that parses | `ok - a branch that parses is proven as today, and its proof runs` (stub ship check ran once, `green in 0s`) |
| ...and its line | `ok - ...and the gate says what it judged, with which parsers and in what time` (`prove change/parse-green: 2 added or modified file(s) of origin/main...change/parse-green parse (luac5.4 -p / Lua 5.4.9, bash -n) in 0 s`) |

Whole row: **`landing queue (prove): 37 checks passed in 7s`** (29 before this branch, 8 of them mine), run twice,
both green.

## Pre-check (my own rows only, alone, load 8.6 <= 12, no build - none of these rows builds anything)

| row | result |
|---|---|
| `node scripts/test-landing-queue-prove.mjs` | 37 checks, exit 0, 7 s |
| `node scripts/test-landing-queue.mjs` (the queue code I touched; also the re-exec and `landing-paths` rows) | 25 checks, exit 0, 3 s |
| `bash scripts/test-fast-rows.sh` (the check table that reads `landing-paths`, where `QUEUE_CODE` I edited is read) | `fast-rows ok (65 checks)` |

`WASM_AGENT_BUILD_CAP_GB=60` was not needed: no row here compiles anything. Nothing was run on another node.

## Cost, measured

- `change/every-proof-leaves-a-record` (the branch this lands with/after): 7 files, **0.1 s**, green - so the branch
the orchestrator stacks beside this one passes the gate as it stands.
- `HEAD~30...HEAD` of this tree: 84 files, **0.9 s**, green (`bash -n`, `luac5.4 -p / Lua 5.4.9`, `JSON.parse`,
`node --check`).
- This tree's whole tracked set (the same parser list, 12 at a time, before the gate existed as an owner): **2420
files, 3.9 s, 0 failures** - so the list does not turn this tree's own files red (no `.js` that is really ESM, no Lua
the 5.4 parser rejects, no shell the tree's bash rejects).
- Its own parse pass on this branch: `parse-check ok: 3 added or modified file(s) ... (node --check) in 0.1 s`, run after
every write.

## Limits, decisions and what I did not do

- **A node with no Lua 5.4 parser fails CLOSED**: a branch that changes a `.lua` (or any judged language whose parser
  is absent) is refused `refused(no_parser: <file>)` (code `parse_check_no_parser`, exit 75) instead of passing
  unjudged. That is a deliberate choice (an unjudged file is not a green file) and it is the one place this gate can
  block a landing for a reason that is not the branch's. This node has `luac5.4`; Windows/darwin nodes that run
  `prove` may not - flagged for the operator, not silently hidden.
- **The `land`/door path does not call it.** The brief put the owner at the prove request ("the place where a worker
  asks for its proof"); the door already runs its own static checks at enqueue (`runStaticChecks`). If the queue's
  prove also needs it, it calls `parseChanged()` - it does; there is no second list.
- **The base is `origin/main` as the canonical checkout has it** at the moment prove runs (prove fetches later, for the
  merge). A stale `origin/main` can only make the diff set the branch's own still (it is a three-dot diff from the
  merge base), so the answer stays about the branch's files.
- **Paths with unusual bytes** are read with `git diff -z` / `git show`, so a quoted path cannot be mis-read.
- No `.md`, `.rs`, `.ps1`, `.py` file is judged - the brief named four languages, and this gate says only what it
  proves.
- Not run: the whole `scripts/fast.sh` suite (not my rows and no build was needed), and nothing on the base - no row
  of mine failed, so there was nothing to compare against the base.
- Amendments: **none received** for this mission during the work.

## ready to prove

Everything this branch changes parses (`node scripts/parse-check.mjs --ref change/prove-request-parses-first`: green),
the prove row is 37/37 green, and a branch whose own file does not parse is now refused in a second instead of after a
15-minute proof.
