# lease-is-seconds: the worker is the prover, the lease merges and pushes

Branch `change/lease-is-seconds` (base `origin/main` 1ec07fec7). Everything below was run on omarchy, in this
worktree. Nothing was pushed: the brief says commit locally, and queue code goes to Fable before land.

## The measurement, reproduced (not quoted)

Live queue, `/home/victor/wasm-agent/checkout/.git/wa-landing-queue/queue.sqlite`:

- **lease seconds, 24 h:** 57 landed rows, median **326 s**, worst 2345 s - `status` now prints exactly that line,
  with `- RED, the checks are on the lease` above the 30 s target.
- **where a landing's seconds go** (`phases` rows of #282-#296): `checks` IS the row - 217, 293, 296, 928, 930, 1149,
  1508 s - while `merge` is 1-9 s, `deploy_gate` 1-7 s, `push` 3-5 s. #290 (a door-proven ship) is `merge 1,
  deploy_gate 5, push 3`: 14 s from grant to landed, with no checks at all.
- **refusals** held the lease with nothing landed: #286 1463 s (`checks_failed`), #289 906 s (`checks_overrun`)
  (`phases` shows `checks: 904`, `merge: 1`).

The fix is therefore not a faster queue: it is running that check somewhere that is not the lease.

## What changed

### 1. `prove`: the worker is the prover (job 1 a-d)

`node scripts/landing-queue.mjs prove --branch <name> [--worktree <dir>] [--owner <id>] [--json]`, and
`scripts/mission.sh prove <name>` (which reads `BRANCH`/`WT` from the mission's `env` and the owner from its
`run.lock`, then the node's own presence row for that worktree). It is a command, never a model's sentence:

- **a.** fetches `origin/main` and merges it INTO THE BRANCH, in the worker's own worktree, so the tree that is
  proven is the tree the queue will push. A conflict is aborted, named with its paths, and handed back
  (`prove_conflict`, round counted). A dirty tree is refused (`prove_dirty`), because a proof names a sha.
- **b.** runs `scripts/ship-check.sh` for the branch's own plan in that tree through `scripts/lib/low-priority.sh`
  (nice 19, idle IO, 4 jobs), in a base tree of its own slot (see the amendment).
- **c.** red: the failing rows are printed one per line (`red: <name> (section)`), the round is recorded, and at
  round three the branch is on the status line as needs-a-human; a green proof is round zero again. A row that is
  not re-runnable by name still comes back as a row. An unjudged run (the machine) is recorded but is not a round
  the worker spent.
- **d.** green: `recordProof` for the merged tree - the tree sha and the retest digest its checks can read - plus
  a `worker-proven` row (branch, merged, base, digest, seconds, plan, by).

It never takes the landing lease, writes the canonical checkout, enqueues a row or pushes.

### 2. The lease merges and pushes only (job 2)

A landing whose merged tree has a proof runs no check. Verified in the suite: the phases row of a worker-proven
landing has no `checks` key at all, and the stub ship check never runs in the canonical checkout.

### 3. Only what moved is re-proven, off the lease (jobs 3, 4b)

- `offLeaseProof` no longer trusts "this branch tip was proven": `provenTree` computes the tree the branch WOULD
  produce on the current `origin/main` (`git merge-tree --write-tree`, seconds, no worktree) and looks up a proof
  for that tree's digest. A stale proof is re-made, with `WA_SHIP_DIFF_BASE` set to the tree it was last proven on,
  so the run selects what moved since - not the branch again.
- The static door does the same for a ship whose proof no longer covers the merge it just made (`reproveFrom`), in
  `door-proof-tree`, off the lease; a tree that already has a proof is never run again.

### 4. Trust (job 4)

- The digest is the identity of the tree to the checks: a proof counts for the tree the landing pushes.
- A worker proof adds the sha: `lastWorkerProof` compares the proven tree with the branch tip, and the landing says
  which case it is in its own line - `the worker proved <sha> in its own tree (Ns): this landing merges and pushes
  only`, or `the worker's proof is for <sha> and the branch has moved since - a commit after a proof voids it`.

### 5. The status line (job 5)

Live, on this node (the row the queue now prints):

```
lease seconds: median 326 s (57 landed in 24 h, worst 2345 s) - target 30 - RED, the checks are on the lease
worker proofs (24 h): 0 proven, 0 red round(s), rounds 3 per branch; needs a human: 0
```

zero worker proofs is the honest number before this lands: nothing calls `prove` yet. The same two lines are in
`status --json` as `lease_seconds` and `worker_proofs`.

## Amendment acted on

**[amendment 2026-12-01T16:00:57Z from the planner]** - item 3's off-lease ship check waited 40+ min on
`<git dir>/wa-factory/ship-base-background.lock`, the one base tree every low-priority run shares.

Acted on, **a base tree per proof slot**: `prove` names `ship-base-work`, the off-lease line
`ship-base-offlease-<slot>` (1 or 2), the door `ship-base-door`; the lease keeps `ship-base` and
`low-priority.sh`'s default is untouched (its own test asserts it). Only a RED run takes that lock at all, so the
stall the amendment measured cannot recur between slots. Three suite rows assert the three names.

**Not acted on:** the amendment's second option (skip the base re-run when the red row is absent from health's
last verdict). It is the option the "OR" makes optional, it is a change to `scripts/ship-check.sh`'s judgement
rather than to which tree it uses, and the 40-minute wait is removed by the slot trees alone.

## Verification

- **`node scripts/test-landing-queue.mjs`: 224 checks passed in 582 s, exit 0** (real bare remote, real canonical
  checkout, real landers). The rows this change adds, each one green in that run:
  prove merges main into the branch (1a); the ship check runs in the WORKER tree at low priority (1b); in a base
  tree of its own; the proof is recorded for the merged tree (1d); a landing on a worker-proven branch holds the
  lease for the merge and the push only (2); its phases row spends nothing on checks; a commit after the proof
  voids it and the branch still lands, proven OFF the lease and in a base tree of its own (4); main moving under a
  proof re-proves it in a proof tree for what moved, and that landing spends the lease on merge+push (3); an
  off-lease proof takes its slot's base tree; a red prove hands rows back with its round, the third says NEEDS A
  HUMAN and the status line counts it, a green proof takes the branch off the line (1c); a conflict comes back with
  its paths and nothing is proven; a tree with no ship check and a dirty tree are refused by name.
- **`scripts/test-low-priority.sh`: every row ok** (it counts the proof sites: now three), re-run on the final tree.
- **What the last suite run does not cover:** it ran on this tree minus the `cmd_prove` owner-parsing fix (the
  fix came from the mission's own proof run, below, and touches `scripts/mission.sh` only). That file is
  `bash -n` clean and its grepped rows re-run green; the JS the suite judges is byte-identical to the run.
- **The mission's own proof, on the real queue: refused by name, no proof written.**
  `bash scripts/mission.sh prove lease-is-seconds --owner ef79381a-7170-407a-90dc-d13342017b41` reached the queue, which
  answered `owner_ended: session ef79381a... ended at 2026-12-01T16:10:03.017Z and no session_presence row names a
  running process; a lease is held by a live session` (exit 75). So this branch has no `worker-proven` row in the
  real queue, and the honest statement is that the mechanism is verified by the suite, not by a proof of this tree.
  Two facts that run measured: this mission's `run.lock` binds no `SESSION` and the node has no presence row for its
  worktree, so `mission.sh prove` fell back to the id the node lists for this session - and the queue refused it
  rather than record an anonymous proof. The first attempt also exposed a real bug in my own `cmd_prove`: it
  resolved (and refused) an owner BEFORE reading the caller's `--owner`; fixed, and the run above is what proves the
  flag now reaches the queue.
- **Base comparison.** On `origin/main` the new rows cannot pass: `prove` does not exist there -
  `node /tmp/lis/base/scripts/landing-queue.mjs prove --branch change/x --owner <uuid> --repo <dir>` prints
  `usage: landing-queue.mjs status|acquire|pin|prune-pins|record|submit|land|preflight|... [options]` and exits 75.
  No earlier suite row was red: the suite was run green before this change as well (it is the same file).

## Not done / still open

- **Nothing was pushed and the queue change is not landed** (the brief: "queue code goes to Fable before land";
  "commit locally; never push").
- **Proven ships ride alone, they do not form a train.** Job 3's "ships proven on the same base land as one train"
  is honoured in what it is for - a proven ship is seconds on the lease - but the train itself runs the checks once
  on the union, and a union of two proven trees has no proof; running it on the lease is the thing this change
  removes, and trusting green+green (this node's own flaky rows say otherwise) would be unsound. So
  `trainAllowed` still excludes a ship whose tree is proven: it lands alone, in seconds, and the next one after it.
- **A whole-suite ship can still reach the lease's check** when the off-lease proof could not run (the machine
  answered 3, or no proof tree could be had): then the landing runs the suite under the holder's bound, as before.
  The measured path (#282/#294, 1200-1522 s with no proof at all) is gone, but this fallback is unchanged.
- **`status`'s lease median** is over `ended_at - started_at` of landed rows, which is the grant-to-landed cost the
  brief measured; a row that waits in the off-lease line before it queues is not counted in it.

## Files

- `scripts/landing-queue.mjs` - `prove`, `provenTree`, `reproveFrom`, `workerProofStatus`, the door/off-lease
  re-proof, the landing lines, the two status lines, the `prove` dispatch and exit codes.
- `scripts/mission.sh` - `prove <name>`.
- `scripts/ship-check.sh` - the base tree per slot, in its own comment and its callers.
- `scripts/test-landing-queue.mjs`, `scripts/test-low-priority.sh` - the rows.
- `docs/LANDING-QUEUE.md` - the command, the flow, and what a landing does with a proof.

