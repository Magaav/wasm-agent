# The factory, fixed and lean: parallel landings without one session disrupting another

Written 12/12 after reading `wasm-agent-findings.zip` (the 12/12 golden-path work) and measuring this
node's own records. Every number below is either measured here or labelled as the findings' box.

## What is true today (measured on this node)

- **The lease serialises everything.** `scripts/landing-queue.mjs` proves a branch in the node's own
  tree; a second proof queues behind the node-wide build lock and the tree is one at a time. Proofs on
  this node have reached a `slot load` of 12 and a `split` of 3296 s.
- **The train exists but never fires.** `landing-queue.mjs:2548` allows a train only when
  `options.ship` or `WA_LANDING_TRAIN=1`, and `wa factory land` proves off the lease, which the queue
  treats as a reason to ride alone. Result: 0 trains, one landing at a time.
- **The last 10 proofs here:** 6 green, 2 red (`deploy-finds-release`, since fixed), 2 died - one with
  `no end record: pid 1805252 is gone` after 31568 s. Nothing reaps a died attempt.
- **Two workers by default.** `rust/wa-capabilities/src/subagents.rs:36` `DEFAULT_MAX_CONCURRENT = 2`;
  writing in parallel needs it raised (`WASM_AGENT_SUBAGENT_CONCURRENCY`, clamp 1..16).
- **Planning costs more than running.** The findings: choosing rows takes 3-9 min per fresh tree because
  `required-rows` builds wa-engine; all 515 Lua rows take 154 s warm. 5 of 6 real patches fell back to
  the whole suite anyway.
- **The findings' bundle applies to current main.** `golden/all` merges onto `aa48c93d` with **0
  conflicts**, 13 files, +327/-6 (verified with `git merge-tree --write-tree`).
- **The golden path pays.** The findings' box: 6 real patches in one train = 1204 s, versus 60 min as 6
  parallel own proofs with 10-15 false reds from load. Serial history: median 19.5 min per landing.

## The zombies, named (each has evidence, not a hunch)

1. **A landing is never judged.** `wa factory status` today: `health STUCK: no verdict for aa48c93d4ce7,
   landed 1.1 h ago, and no health run is alive`. The release v0.1.15 shipped unjudged.
2. **Died attempts accumulate.** Queue records with no end record and a vanished pid stay in history and
   read as `died`; nothing closes or retries them.
3. **Two spellings of one path.** `wa factory --help` lists `wa factory release` and
   `wa release cut --commit <sha>` - the same cut, two verbs, two places to get it wrong.
4. **Lanes that cannot fail.** `deploy not measured (target 60 s)`, `release not measured (target 10
   min)`, `artifact newest published d24e23d73c8a, 466 commits behind main`. A lane with no measurement
   is decoration; it never turns red.
5. **Fifteen rows are never charged** (`flaky deploy-finds-release, mission-*, node-pins,
   nodes-probe-not-attached x2, scratch-live, test-bash-field-parity.lua x2, ...`) and the suite has been
   `past budget 24x`. Each costs time on every run and gates nothing.

## The plan, in order (each step has its own gate)

**P1 - land the golden path as one change.** `golden/all` from the findings bundle: one build of wa and
wa-engine per main commit (`scripts/lib/main-build.sh`), checks after landing, a proven branch riding the
train, lean failed evidence, and the ledger tracer probe. Gate: its own new tests
(`test-fast-binary.mjs`, `test-landing-queue-train.mjs`) run by me, then the door's proof, then health.

**P2 - make parallel writing possible.** `WASM_AGENT_SUBAGENT_CONCURRENCY=6` in `~/.wasm-agent/env`
(6 workers, 10 cores), and the per-session subagent cap lifted from 1. Gate: two sibling children write
and hand off at the same time, and the measured wall time is better than two serial children.

**P3 - the hand-off check, so workers stop proving.** A child's own check is seconds to ~2 min: parse
check, clean merge against main, and its own new or changed rows on main's binary (staged Lua, no cargo).
No full proof inside a worker, ever. Gate: a child lands a change without touching the lane.

**P4 - turn the train on.** `WA_LANDING_TRAIN=1`; the lane merges up to 6 ready branches onto main in ONE
fixed warm worktree, builds once, runs all Lua rows, the Rust tests of touched crates and the contract
checks the diff reaches; green pushes all, red names the suspect rider and drops it. Gate: 3 branches
landed in one train, and the red-rider path exercised deliberately.

**P5 - the dev-mode brief in the envelope.** When the session runs `wa chat --dev <dir>`
(`lua/core/reload.lua:46`), the subagent envelope gains a short block - the harness's own repo, your work
lands through `wa factory land <branch>`, `wa factory --help` for the surface, do not prove your own
branch with the full suite, hand off when committed and pushed. Gate: a fresh child given only that brief
lands a one-line change unaided.

**P6 - lean, and one path.** Every verb in `wa factory --help` has exactly one spelling; a lane without a
measurement is deleted or given one; the 15 uncharged rows are fixed or removed; `docs/FACTORY.md`
becomes the single path, and the zombies in P1-P5 are recorded as removed, with the row that keeps them
from coming back.

## What it buys (projected, from the findings' ratios)

| today | after |
|---|---|
| one landing at a time, median 19.5 min | a train of up to 6, projected 5-10 min plus one re-run per red rider |
| 6 patches = ~2 h serial | 6 patches = 20 min measured on the findings' box |
| workers prove their own branch, 10-15 false reds under load | workers hand off in ~2 min, the lane proves once |

## Open decisions (the operator's, not mine)

1. **Concurrency 6?** It is 6 workers on a 10-core node; the findings call 6 reasonable.
2. **Train on by default?** `WA_LANDING_TRAIN=1` globally, or only for `wa factory land`.
3. **`pipeline-freeze.patch`** needs the AGENTS.md limit raised 7,000 -> 7,400 bytes, or the rule
   shortened. Not applied.
4. **The Ubuntu 24.04 tracer fix** (`fix-watrace-null-path-on-main.patch`) is not on main; land it only
   if a node runs 24.04.
