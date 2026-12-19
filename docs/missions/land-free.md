# land-free — every top-level session lands in parallel, with no operator and no lease (Victor 15/12: "go")

Goal (Victor 15/12): any top-level session lands its own proven branch, in parallel with other sessions, without
Victor, without taking the lane lease, and without staying alive until the merge. Later (mission land-free-fleet,
not this one) other nodes land the same way. Design approved 15/12; the two answers: (a) a machine reviewer replaces
the person for every path EXCEPT the lane-policy files; (b) the lane-policy guard stays.

## The measured walls (15/12, avell; each one is an item)

1. LEASE IS ONE OWNER. `wa factory land` on two GREEN branches (f8f461bb, health-confirm-runs-rows) answered
   `refused: the request names owner be99c6e8..., the lane is leased to orchestrator:224075fa... Nothing was queued.`
   Only an operator verb (`lane-owner.mjs grant`) moved it.
   FIX: admission is per request, not per lease. Any top-level session (process lineage, lib/lane-guard.mjs
   callerSession; never a subagent: WASM_AGENT_PROVENANCE=child) may `request` its own proven tip. The runner
   serializes only the merge (the train already batches). The lease survives only as an optional HOLD an operator
   sets to pause admission (`lane-owner.mjs hold|release-hold`), never as a precondition to land. `status` says
   which sessions have requests in flight.
2. OWNER MUST STAY ALIVE. #205 was approved, then `rejected policy_refused owner_stale: session 9346380d has not
   been active for 3631s (limit 900s)`.
   FIX: once a request is admitted (proven tip + admission), the lane owns it to the end; the owner's liveness is
   never re-checked at merge. The owner is notified of the verdict (its completion/wake path), and a request of an
   ended session still lands. Keep the tip re-check (exact SHA, green proof of it).
3. A REJECTION CLOSES THE SHA FOREVER. #199 `landing-queue land hit its 30 min cap`, #206 a GitHub outage
   (`git ls-remote` silent 20 s) - both `rejected other`, then `was rejected and stays closed ... Nothing was queued`;
   the only way back was a new commit and a new proof.
   FIX: every rejection carries a cause class: `branch` (a red row the branch adds, a conflict, policy) closes the
   SHA; `environment` (cap, network/remote unreachable, runner died, disk, lane bug) re-queues the same SHA
   automatically with backoff (bounded attempts, each logged), and `land` says "re-queued: <cause>, attempt n/N".
4. A PERSON MUST REVIEW. #205 `needs_review ... 2053 changed lines > 400: a person reads a diff this size`.
   FIX: the size gate (and every needs_review that is not the lane-policy guard) is satisfied by an INDEPENDENT
   machine review: a read-only reviewer subagent (the existing second-reader pattern) that is not the author's
   session or a child of it, reads the exact proven diff, and records APPROVE / APPROVE WITH FIXES / REJECT with
   findings in the queue record (`review: machine <session> <verdict> <sha>`). APPROVE lands; anything else
   returns to the owner. The lane-policy guard (`scripts/lib/lane-guard.mjs`, `policies/landing-policy.json`,
   the lane-lease/admission code - list them in ONE place) still needs a person: unchanged, and say so in the
   refusal.
5. FLAKY ROWS TURN PROOFS RED. E's proof: `SHIP-FAIL nodes-probe-not-attached (red twice here, green twice on
   main)`; `wa factory status` already lists nodes-probe-not-attached, deploy-alive-hold, health-waiting-on-op,
   term-pair-mismatch, ... as `not charged (24h): flaky`.
   FIX: the proof reads the same flaky judgement health writes; a red row on that list is re-run alone and charged
   to the branch only if it is red alone AND the branch touches its module (factory/module-map.json). The proof
   log names each forgiven row and why.
6. (measure only, fix if cheap) PROOFS PILE UP: 11 proofs ran at once on this laptop (450-3876 s each). Record
   in REPORT.md the wall time of N parallel proofs vs serial; if a cache of row results by merged tree hash is a
   small change, do it; otherwise write it as the next item.

## Rules
- Obey ARCHITECTURE.md laws (law 17 one owner, law 21 lean: delete the paths this supersedes, e.g. the lease as a
  landing precondition and the owner_stale check at merge).
- One item per commit, each with its row: a test that FAILS on the base and passes on the fix (scripts/test-*.lua
  / .mjs rows are auto-discovered; name each in REPORT.md with its base/fix result).
- In your first commit add this brief as docs/missions/land-free.md and a QUEUE.md row ("land-free | running |
  Victor 15/12 go").
- `scripts/lib/lane-guard.mjs` is changing in #203 (factory-boring B, item 10: WA_OPERATION_SESSION fills the
  lineage gap). It is landing now; merge origin/main once it is on main and build on its callerSession.
- Commit locally; prove with `scripts/mission.sh prove land-free`; do NOT push or land: the coordinator lands it
  (it changes the lane's own rules, so Victor approves that landing).
- Docs: docs/FACTORY.md says what is true after the change (who may land, what a rejection class does, who reviews).

## Done when
- Two top-level sessions, neither holding a lease, each land a proven branch, in parallel, with no operator verb:
  a fixture (scratch repo, stub remote) proves it, plus one real measurement on avell in REPORT.md.
- A request whose owner session ended still lands; an environment rejection re-queues the same SHA; a size-gated
  diff lands on a machine APPROVE; a lane-policy diff still waits for a person.
- A flaky-listed row red in a proof is forgiven by name when the branch does not touch its module.

