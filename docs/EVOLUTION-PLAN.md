# The evolution plan

What the operator described, as the plan to implement it. Nothing else is in this file: no measurements
annex, no roadmap. The roadmap and its numbers live in `docs/FACTORY-PLAN.md`; this is the plan for the
two mechanisms that let many agents evolve this repo at once, plus the surface that keeps it one path.

---

## 1. The law: `never` is a default, and a higher layer may lift it

Today the harness writes absolutes - a worker *never* takes the build lock, a worker *cannot* be steered
mid-run. That is the right default and the wrong law. The law becomes:

> **Default-deny, parent-grantable, recorded.** Every restriction starts as a default that the layer
> above may lift for the layer below - operator over master, master over session, session over subagent -
> one step, never sideways, never for itself. A grant is a fact in the receipt. A grant buys the right to
> queue for a shared resource, never a bypass of it.

Implementation:

- `locks` on `subagent start` gains `build` and `steer` beside `tools`, `paths`, `nodes`, `budget`,
  `may_land`, `may_spawn`. All default to **false**.
- Only the calling layer may set them, and only for the child it starts. A child cannot widen itself, and
  a sibling cannot widen a sibling.
- A granted `build` lets the child **queue for** the node-wide build lock; the lock still serialises heat.
  The default is unchanged: a worker that was not granted never takes it.
- Every refusal keeps a name (`build_lock_not_granted`, `steer_not_granted`), so an ungranted attempt is
  legible instead of mysterious.
- The grant is printed in the child's receipt, so "who allowed this, and who allowed that" always has an
  answer afterwards.
- Where it is written down: `AGENTS.md` (one line under *How work lands*) - blocked today by the 7000 B
  budget in `scripts/check-instructions.mjs:41`, so it also lives in `docs/SUBAGENTS.md`.

## 2. `/options`: a balloon in the TUI, a node default, an appended block

- `/options` opens a **balloon in the TUI, exactly like `/login` or `/status`** (the slash registry in
  `lua/core/commands.lua`): one row per switch, its value, and **where the value came from** -
  `session`, `node default`, `env`.
- `dev` is selected from inside the balloon and saved there; `/options dev on` typed at the prompt does
  the same thing.
- **The default propagates.** Flipping a switch writes the **node default** (`~/.wasm-agent/env`), so every
  session created from this node afterwards inherits it. `dev` is off by default: a session starts with
  `--dev <dir>` or flips `/options dev on` once, and nobody repeats it again.
- **Append, never rebuild.** The flip appends a block to the context; flipping back appends a two-line
  `dev off` note. Nothing is rewritten, no restart, and the earlier prompt cache survives the switch.
- **Self-explaining.** `wa status` and `wa --build-info` print `dev: on (node default, set by session
  d7026e19 at 10:52)`. `/options dev off` writes the default back and says so, so an experiment cannot
  leave a node silently in dev mode.
- **Where it lives:** the switch, the node default and the appended row are `lua/core/dev_mode.lua`; the
  balloon is `lua/core/options_cli.lua` (its row is in `lua/core/commands.lua`, its mid-run page in
  `lua/core/local_views.lua`); the provenance line is printed by `lua/core/status.lua` and, without an
  interpreter, by `rust/wa-host/src/build_info.rs`; the row that holds all of it is
  `scripts/test-options-dev.lua`.

## 3. The dev envelope: what a dev-mode agent is told

When dev is on, the appended block says, in brief:

> This node is evolving its own harness: the checkout you are in is the repo that builds `wa`.
> Land work through `wa factory land <branch>`; `wa factory --help` is the whole surface.
> Do not prove your own branch with the full suite - hand off when the work is committed and pushed.

- Children of a dev session are dev too, and receive the same block.
- The block is short on purpose: it points at `wa factory --help` instead of restating it.
- Where it lives: `lua/core/dev_mode.lua` (`block` / `off_note`, appended by `explain`), and a child's copy
  is written where the child is started (`lua/core/subagents.lua`).
- Acceptance: a fresh child, given only this block, lands a one-line change unaided.

## 4. Parallel evolution, without one session disrupting another

Today a single lease serialises landings: one proof at a time, in the node's own tree, and any session
that moves that tree kills the proof. The plan:

- **Write in parallel.** Several sessions and children edit and commit at once; `WASM_AGENT_SUBAGENT_CONCURRENCY`
  raised from its default of 2, and the per-session subagent cap lifted.
- **Hand off, do not prove.** A child's own check is seconds: parse, a clean merge against main, and its
  own changed rows on main's binary. No full proof inside a worker, and the build lock only when granted
  (section 1).
- **One lane, one warm tree.** The lane merges up to six ready branches into ONE fixed worktree that no
  session owns and nobody else moves, builds once, runs the rows and the checks the diff reaches, and
  pushes all of them together. A red rider is named and dropped, the rest ride on.
- **The judge stays.** `wa factory health` judges main's tip beside the train and remains the only thing
  that can revert a landing.

## 5. One path, no zombies

The surface after the lean - seven verbs, one spelling each:

| verb | what it is |
|---|---|
| `wa factory land <branch>` | the only way onto main; proves via the lane, rides the train |
| `wa factory health` | judges main's tip; the only thing that can revert a landing |
| `wa factory status [--json]` | read-only: the lanes on one screen |
| `wa factory next` | read-only: the one command due, and why |
| `wa factory release [--commit <sha>]` | the cut; **absorbs `wa release cut`** |
| `wa factory deploy [--commit <sha>]` | installs a release on this node |
| `wa factory measure` | times install and update from the public channel |

- **Retired:** `wa release cut` (a second spelling of `release`), and the `--resume`/`--again` variants
  that are really "run the same verb again" - `--again` survives only on `land` and `deploy`, meaning
  *re-prove, ignore the cached proof*.
- **Not verbs:** `ship`, `update`, `install` are the three *lanes* in `status`; the table above is the only
  way to act on them.
- **A lane must be able to fail:** a lane with no measurement is deleted or given one, and a row that is
  never charged (flaky, excluded, past budget) is fixed or removed - otherwise the factory reads green
  while nothing is being judged.

## 6. Done when

1. Two children evolve the factory at the same time and **both land**, neither killing the other's proof.
2. A docs-only change lands in under two minutes.
3. `wa factory --help` lists exactly the seven verbs of section 5.
4. `/options` shows every switch with its value and provenance, and a flip survives into new sessions.
5. A fresh child in dev mode, told only the block of section 3, lands a one-line change unaided.
6. A worker that was not granted `build` is refused **by name**, and a granted one queues instead.
