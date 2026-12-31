# Verification pool (opt-in, Linux, Python 3.10+)

The unit is a **node**, not a job or a shared fleet board. Use one explicit absolute
`--state` (the node's `.wasm-agent` directory) on local storage with flock and `/proc`.
No service, timer, migration, default change or permission to clean a live node is implied.

1. Start with `python3 factory/verification-pool.py --state STATE report`. Add `--backlog PATH`
   and `--evidence PATH` once per historical owner / durable store, using disjoint paths.
   These arguments are measurement only; not an adoption or deletion list. Reports give
   allocated bytes (`st_blocks * 512`, hard links counted once per resource, no following
   symlinks), not guaranteed free-space deltas on compressed or shared storage. Live counts
   can race. The board, Git database and queue logs/receipts remain separately owned.
2. In a **scratch fixture**, provision with `init --slots N --peak BYTES --floor BYTES
   --cache-bytes BYTES`. This creates a new private `factory/verification-v1` or refuses.
   Choose a measured worst-case incremental peak including checkout, build and temporary
   output, plus a node-specific floor (see `scripts/check-disk-floor.sh`). No implicit zero.
   Before launching, available bytes must cover floor + full peak for each active slot +
   the next peak. This deliberately over-reserves partially spent peaks. It isn't a quota:
   unrelated writers, other filesystems and a job exceeding its estimate aren't controlled.
3. `run --repo REPO --commit FULL_SHA --owner LABEL -- COMMAND ...` reserves and executes.
   `WA_VERIFICATION_STATE=STATE` opts the queue's worker **prove** plan and ship command
   into this path. Merging and authoring checks stay with the worker. Door, base reruns,
   legacy build islands, external caches and other lanes keep their existing owners and caps.
   Use one Git common directory per pool: a slot stays attached to its original repository.
   Reuse checks exact detached, locked registration, clean index/worktree including ignored
   files, then checks out without force and verifies again before and after execution.
   A moved, dirty, partially created or ambiguous checkout is held for manual review.
4. `reconcile` is a dry run. Only `reconcile --apply` and `run` reclaim. A supervisor and its
   child inherit an exclusive slot descriptor. A recorded live process group also blocks
   reuse, even if a runtime closed inherited descriptors. No heartbeat age or board expiry
   grants authority. Admission reconciles idle slots and completion releases scratch and
   evicts over-cap cache. Pressure also evicts idle reproducible cache. Schedule reconciliation
   separately for idle local pools if authorized; the opt-in fleet prover does it every minute
   between jobs. JSON on stderr reports reclamation, refusals and reservation pressure;
   refusal exits 75 on `run`. Review per-slot refusals even on successful inventory passes.

The pool is for **trusted, synchronous** proof commands, not a security sandbox. No other
writers, editors, daemonization, nested mounts or lock-bypassing users in these directories.
Only `TMPDIR`/`TEMP`/`TMP` and `CARGO_TARGET_DIR` are disposable; never route durable evidence
there. The cache is sealed by metadata while idle; unexpected changes, nested Git stores,
receipt markers, `.pin` and overlapping `clean/pins` block cleanup. Do not change pins during
a run. A crash during checkout or partial eviction may need manual inspection rather than
an unsafe retry. There is **no** branch/worktree retirement: historical cleanup needs separate
ownership, inactivity, draft/pin and exact remote-main ancestry checks and a reviewed dry run.

Fleet prototype: `scripts/fleet-prove.mjs --verification-state STATE` **instead of** `--tree`,
with an absolute **node-local** `--mirror` already carrying the lane's published `refs/spec/*`.
No transport or remote provisioning. The worker checks the exact ref and SHA, uses scratch
for shard inputs/failure names and returns them to the board before reporting a verdict.
Resource failure returns the claim without a code verdict. No fallback to the legacy tree.

Offline proof: `bash factory/test-all.sh verification-pool`. The eight-job fixture alternates
commits with 8 KiB scratch and 16 KiB new cache per job under a 64 KiB cap. On the original
fixture filesystem, one tree + scratch + cache retained 8–72 KiB, cycling after job five.
This measures disposable space, not production throughput, Git history or durable evidence.
