# Factory pipeline: the standing direction

The goal is that every change is proven exactly once, by the rows it can affect, and lands without redoing work. Each step below has a judge: a test that would show the step is unsound.

## The names

The steps follow well-known practice: hermetic tests, content-addressed result caching, test impact analysis, and a planning merge queue (the "not rocket science" rule: main is always green). This is the design of Bazel, Buck and Nix. Ours differs by recording inputs first and enforcing them after.

## Victor's laws that bind it

- "No rework. A redo - a re-proof, a rerun, a retry, a second amend round - is a defect with a cause and an owner; fix the cause, do not make the redo faster." (02/12/2026)
- Every hand move becomes deterministic.
- Guards, not gates: nothing waits on the landing path; health and revert run beside it.
- One question, one owner: a fact has one place that decides it.
- Models see only `run`.

## The steps, in order

1. **Retests never run on the lease** (mission retest-never-runs-on-the-lease).
   - Today: written and read; proves alone after the stack 2 landing.
   - Measured 02/12: 16 of the last 30 landings ran checks while holding the lease, 10,562 s in total; 4 were refused after holding it, 4,478 s for nothing.
   - A landing with no proof for its exact tree proves off the lease first; the lease only merges, runs the deploy gate and pushes.
   - Judge: the count of checks run on the lease (target 0), and the lease median against the 30 s target.
2. **Checks and Rust changes run only their own rows** (test impact analysis).
   - Checks are rows: landed 02/12 (contract-checks-are-rows, #319).
   - Rust: mission rust-change-runs-its-own-rows maps a changed crate to the rows that load or name it. The kernel, host, `.wit` files and `Cargo.lock` still run the whole suite.
   - Judge: a deliberate behaviour-changing break in a file must turn red only rows in its selected set. Any red row outside the set puts that crate back on the whole suite. First run: the night of 02/12.
   - Depends on: a working health guard (step 0 below).
3. **Every proof leaves a record** (mission every-proof-leaves-a-record).
   - Each proof writes what it cost, what it ran and how it ended, and a killed proof is recorded as died.
   - A proof is not proven when its own rows were called "already red on main".
   - Today: ready, in stack 2.
4. **Rows record the inputs they really used** (hermetic tests; mission rows-record-their-inputs).
   - A row that reads the clock, the network, the real home or an undeclared variable is named non-hermetic.
   - Today: step 0 (measure only) running; it records a 50-row sample twice to test that the record is stable.
5. **Results cached by input digest** (content-addressed caching).
   - A green row whose recorded inputs did not change is not run again.
   - Depends on step 4, on the health guard, and on every-proof-leaves-a-record.
   - The limit of steps 4 and 5: observation can miss an input, and a missed input is a false green. That is why step 7 exists, and why each step has a deliberate-break judge.
6. **The queue plans the cheapest path up front, deterministically** (a planning merge queue).
   - From each queued branch's diff and the row records, the queue knows which branches interact.
   - Branches that do not interact prove in parallel and land with no re-proof. Branches that interact are stacked.
   - The plan is a pure function of queue, trees, records and main's tip: byte-identical for the same inputs, ties broken by queue id. Load decides only the number of slots.
   - Until it exists, stacks are built by hand (see the dated file).
7. **Inputs enforced, not only recorded.**
   - wa itself is the sandbox where it can be: a pinned released wa enforces, and the tree's wa is what is tested.
   - WASI isolation for what runs in components; OS-level isolation for native children.
   - The recorded input list becomes the row's allow-list. A read outside it fails the row by name, and re-recording is an explicit diff in the branch.
   - wa as the sandbox is Victor's suggestion (02/12/2026). The enforcing wa is a pinned release, so a kernel change cannot loosen its own sandbox.
   - Step 0 of rows-record-their-inputs reports what wa can confine today.
8. **A landing is a ref swap, with no lease** (mission land-is-a-ref-swap).
   - Landing is merge-tree + commit-tree + push --force-with-lease as the compare-and-swap: no working tree and no lease. Landings that do not interact are batched.
   - Starts after retest-never-runs-on-the-lease is on main; its step 0 measures what still needs a working tree.
9. **The node hosts the repository** (node-hosts-the-repository; a design note first, nothing built yet).
   - Land is an operation with a recorded actor; GitHub becomes a mirror; a second node becomes the first replica.

Steps 8 and 9 take their ideas, not their software, from Anthropic's "Redesigning source control" (13/10/2026).

## Step 0: the guard the trade depends on

Steps 2, 5 and 6 trade re-running for trust in a record, so they need health to run everything beside every landing and to revert a breaking one. On 02/12 health had given no verdict for four landings. Mission health-verdict-has-one-owner fixes that:
- one record with one writer;
- "not judged" is written instead of silence;
- build holds so a running proof's binary is never evicted;
- a mass red is still red.

Rust narrowing lands only after it is on main and has given a real verdict.

## Second phase, by Victor's word

First-draft quality: a change is right the first time it is proposed, not after review rounds.

## The measure

The time from Victor's ask to running on avell, per feature.
