# The factory: one path, parallel landings, and the laws that let agents evolve it

**This file is the resume point.** It carries the decisions taken on 12/12, the measurements they rest on,
and the steps in order. A session that picks this up reads section 6, takes the first step whose state is
`TODO`, and lands it. Nothing here is a wish: each step names its own gate.

| # | step | state |
|---|---|---|
| P0 | facts: the findings bundle applies to current main, the red rate is known | **DONE** |
| P1 | land `golden/all` (one build per main commit, checks after landing, proven rides the train) | TODO |
| P2 | parallel writing: concurrency 6, per-session cap lifted | TODO |
| P3 | the hand-off check: workers stop proving, and may not take the build lock unless granted | TODO |
| P4 | the train on: one warm lane tree, up to 6 branches, red rider named | TODO |
| P5 | `/options` + the dev brief in the envelope | TODO |
| P6 | lean: one verb path, no lane without a measurement, no uncharged row | TODO |

---

## 1. What is measured (12/12)

On this node:

- **The lease serialises everything.** `scripts/landing-queue.mjs` proves a branch in the node's own tree;
  a second proof queues behind the node-wide build lock, one tree at a time. Recent proofs reached
  `slot load 12` and `split 3296 s`.
- **The train exists but never fires.** `landing-queue.mjs:2548` allows a train only when
  `options.ship` or `WA_LANDING_TRAIN=1`, and `wa factory land` proves off the lease, which the queue
  treats as a reason to ride alone. Result: 0 trains, one landing at a time, median 19.5 min.
- **The last 10 proofs here:** 6 green, 2 red (`deploy-finds-release`, since fixed), 2 died - one with
  `no end record: pid 1805252 is gone` after 31568 s. Nothing reaps a died attempt.
- **Two workers by default:** `rust/wa-capabilities/src/subagents.rs:36` `DEFAULT_MAX_CONCURRENT = 2`
  (`WASM_AGENT_SUBAGENT_CONCURRENCY`, clamp 1..16).
- **The findings' bundle applies to current main:** `golden/all` merges onto `aa48c93d` with **0
  conflicts**, 13 files, +327/-6 (verified with `git merge-tree --write-tree`).

On the findings' 4-core box (ratios carry over, absolute times will be shorter here):

| what | measured |
|---|---|
| all 515 Lua rows on main, warm binary, 8 jobs | 154 s |
| all 245 contract checks | 1040 s |
| incremental release build after 4 Rust crates | 219 s |
| 6 real patches as ONE train (build + all rows + Rust tests) | 1204 s |
| the same 6 as 6 parallel own proofs | 60 min, plus 10-15 false reds from load |
| planning rows for a fresh tree (`required-rows` builds wa-engine) | 200-545 s, 5 of 6 patches fell back to the whole suite |

**The one idea:** the lease is not the enemy, *proving per branch* is. Change the unit of proof from the
branch to the train: workers write in parallel and hand off in seconds; the lane merges up to 6 branches
into one fixed warm worktree, builds once, runs everything, and pushes all of them.

## 2. The zombies, named (evidence, not a hunch)

1. **A landing is never judged.** `wa factory status`, 12/12: `health STUCK: no verdict for aa48c93d4ce7,
   landed 1.1 h ago, and no health run is alive`. v0.1.15 shipped unjudged.
2. **Died attempts accumulate.** Queue records with no end record and a vanished pid stay in history and
   read as `died`; nothing closes or retries them.
3. **Two spellings of one path.** `wa factory --help` lists `wa factory release` and
   `wa release cut --commit <sha>`: the same cut, two verbs.
4. **Lanes that cannot fail.** `deploy not measured (target 60 s)`, `release not measured (target 10 min)`,
   `artifact newest published d24e23d73c8a, 466 commits behind main`. A lane with no measurement is
   decoration; it never turns red.
5. **Fifteen rows are never charged** (`flaky deploy-finds-release, mission-*, node-pins,
   nodes-probe-not-attached x2, scratch-live, test-bash-field-parity.lua x2, ...`) and the suite has been
   `past budget 24x`. Each costs time on every run and gates nothing.
6. **A proof runs in the operator's own checkout**, so a session's own `git checkout`, `fast.sh` or a
   build moves the tree under it. Observed twice today: `died - tree moved under the run: HEAD b7f4b4059512`.
   This is the "one session disrupting another" that this plan exists to remove.

## 3. THE LAW: `never` is a default, not a wall

> **Default-deny, parent-grantable, recorded.** Every restriction starts as a default that the layer
> above may lift for the layer below - operator over master, master over session, session over
> subagent - one step, never sideways, never for itself. A grant is a fact in the receipt, so the
> question "who allowed this, and who allowed that" always has an answer. A grant buys the right to
> queue for a shared resource, never a bypass of it.

What it changes, concretely:

- A child starts with `build: false`, `may_land: false`, `may_spawn: false`, `steer: false`. These are
  defaults of `locks` on `subagent start`, not refusals with no key.
- The parent widens explicitly (`locks: { build: true }`), the child cannot widen itself, and a sibling
  cannot widen a sibling. The grant is printed in the child's receipt.
- A granted `build` lets the child **queue for** the node-wide build lock; the lock still serialises heat.
  Today's absolute rule ("a worker never takes the build lock") becomes the default, which is what it
  always was in intent.
- The same shape replaces the other absolutes: "a worker cannot be steered mid-run" becomes default-deny
  with a parent-granted `steer`.
- Every refusal keeps a name (`build_lock_not_granted`), so an ungranted attempt is legible rather than
  mysterious.

**Where it must also be written:** `AGENTS.md`, as one line under *How work lands*. It is blocked today by
budget: `AGENTS.md` is 6958 B against `INJECTED_BUDGET_BYTES = 7000` in `scripts/check-instructions.mjs:41`
(42 B free). Raising it to ~7150 is an operator edit, as the 04/11 note in that file shows; the line is
~140 B. Until then the law lives here and in `docs/SUBAGENTS.md`.

## 4. `/options`: node switches, chosen in a balloon, appended not restarted

- **The balloon.** `/options` opens a balloon in the TUI exactly like `/login` or `/status`
  (`lua/core/commands.lua`, the slash registry at `:230`): one row per switch, its current value, and
  where the value came from - `session`, `node default`, `env`.
- **Selecting.** `dev` is toggled from inside the balloon and saved; the typed form `/options dev on`
  works too. First switches: `dev`, `train` (`WA_LANDING_TRAIN`), `concurrency`
  (`WASM_AGENT_SUBAGENT_CONCURRENCY`).
- **Propagation.** A toggle writes the **node default** (`~/.wasm-agent/env`), so every session created
  from this node afterwards inherits it: `dev` is off by default, and one session either starts with
  `--dev <dir>` or flips `/options dev on` - and nobody repeats it again.
- **Append, never rebuild.** Flipping appends a block to the context; flipping back appends a two-line
  `dev off` note. Nothing is rewritten, no restart, and the earlier prompt cache survives the switch.
- **The dev block** (what gets appended when dev is on): *this is the harness's own checkout; your work
  lands through `wa factory land <branch>`; `wa factory --help` is the surface; do not prove your own
  branch with the full suite; hand off when the work is committed and pushed.* Children of a dev session
  are dev too, and get the same block.
- **Self-explaining.** `wa status` and `wa --build-info` print `dev: on (node default, set by session
  d7026e19 at 10:52)`. `/options dev off` writes the default back and says so. A node left in dev mode
  cannot hide.

## 5. The verbs, after the lean - one spelling each

| verb | what it is |
|---|---|
| `wa factory land <branch>` | the only way onto main; proves via the lane, rides the train |
| `wa factory health` | judges main's tip; the only thing that can revert a landing |
| `wa factory status [--json]` | read-only: the lanes on one screen |
| `wa factory next` | read-only: the one command due, and why |
| `wa factory release [--commit <sha>]` | the cut; **absorbs `wa release cut`** |
| `wa factory deploy [--commit <sha>]` | installs a release on this node |
| `wa factory measure` | times install and update from the public channel |

**Retired:** `wa release cut` (duplicate of `release`), and the `--resume`/`--again` variants that are
really "re-run the same verb" - `--again` survives only on `land` and `deploy`, meaning *re-prove, ignore
the cached proof*.

**Not verbs:** `ship`, `update`, `install` are the three *lanes* in `status`; the table above is the only
way to act on them.

Seven verbs: one judge (`health`), two that change nothing (`status`, `next`), four that act.

## 6. The steps, in order, each with its gate

**P1 - land the golden path as one change.** `golden/all`: one build of wa and wa-engine per main commit
(`scripts/lib/main-build.sh`), checks after landing, a proven branch riding the train, lean failed evidence,
ledger tracer probe. *Gate:* its own tests (`test-fast-binary.mjs`, `test-landing-queue-train.mjs`) run by
the operator, then the door's proof, then health.

**P2 - parallel writing.** `WASM_AGENT_SUBAGENT_CONCURRENCY=6` in `~/.wasm-agent/env` (6 workers on 10
cores), per-session subagent cap lifted from 1. *Gate:* two siblings write and hand off at once, and the
wall time beats two serial children.

**P3 - the hand-off check.** A child's own check is seconds to ~2 min: parse, clean merge against main, its
own new or changed rows on main's binary (staged Lua, no cargo). No full proof inside a worker; the build
lock only with a granted `build` (section 3). *Gate:* a child lands a change without touching the lane.

**P4 - the train on.** `WA_LANDING_TRAIN=1`; the lane merges up to 6 ready branches onto main in ONE fixed
warm worktree (never the operator's checkout - see zombie 6), builds once, runs all Lua rows, the Rust tests
of touched crates, and the contract checks the diff reaches; green pushes all, red names the suspect rider
and drops it. *Gate:* 3 branches landed in one train, and the red-rider path exercised deliberately.

**P5 - `/options` and the dev brief.** Section 4, plus the envelope: when dev is on, the block is appended
and inherited by children. *Gate:* a fresh child given only that block lands a one-line change unaided.

**P6 - lean, and one path.** Section 5's table becomes the whole surface; a lane without a measurement is
deleted or given one; the 15 uncharged rows are fixed or removed; the zombies in section 2 are recorded as
removed, each with the row that keeps it from coming back; `docs/FACTORY.md` points here.

## 7. What it buys

| today | after |
|---|---|
| one landing at a time, median 19.5 min | a train of up to 6, projected 5-10 min plus one re-run per red rider |
| 6 patches ~2 h serial | 6 patches 20 min (measured on the findings' box) |
| workers prove their own branch, 10-15 false reds under load | workers hand off in ~2 min, the lane proves once |
| a proof can be killed by the operator's own checkout moving | the lane is one fixed tree nobody else touches |

## 8. Open decisions (the operator's, not an agent's)

1. **Concurrency 6?** 6 workers on a 10-core node; the findings call 6 reasonable.
2. **Train on by default?** `WA_LANDING_TRAIN=1` globally, or only for `wa factory land`.
3. **`AGENTS.md` budget 7000 -> ~7150**, so the law of section 3 fits as one line.
4. **`pipeline-freeze.patch`** also needs the AGENTS.md limit raised (to 7,400 in its form) or the rule
   shortened. Not applied.
5. **The Ubuntu 24.04 tracer fix** (`fix-watrace-null-path-on-main.patch`) is not on main; land it only if
   a node runs 24.04.

## 9. What we learned trying to land this very document

A docs-only branch (`docs/factory-plan`, one markdown file) went **red** on the door:
`SHIP-FAIL scripts/test-subagent-in-script.lua (red twice here, green twice on main aa48c93d4)`, alongside
`FAIL fast-row-environment: the probe row passed without confirming the table it was given`. A markdown
file cannot reach either row. Two suspects, both of them zombie 6: the proof runs in the operator's
checkout, and the fast path reported a **stale binary** (`build 0ea27c139b0d is not this tree`) before it
rebuilt. Until P1/P4 land, a docs change can be refused for reasons that have nothing to do with it.
