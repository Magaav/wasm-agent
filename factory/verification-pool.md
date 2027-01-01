# Verification pool (opt-in, Linux, Python 3.10+)

The unit is a **node**, not a job or a shared fleet board. Use one explicit absolute
`--state` (the node's `.wasm-agent` directory) on local storage with flock and `/proc`.
No service, timer, migration, default change or permission to clean a live node is implied.

1. Start with `python3 factory/verification-pool.py --state STATE report --inventory --repo REPO`.
   No initialized pool required. `--inventory` scans session and `worktrees/` trees, maps
   `build/target` islands by the one-build-root key and separates legacy, unmatched and
   node-wide stores. `--repo` includes Git-common `wa-landing-queue` evidence, `wa-factory`
   files and its unclassified directories. Add `--backlog PATH` or `--evidence PATH` for
   other disjoint roots (old clones, board, custom queue). Nothing discovered is adopted.
   JSON `backlog` and `evidence` are path rows; `by_owner` and `by_lifecycle` sum allocated
   bytes (`st_blocks * 512`, each inventory inode charged once, no symlink traversal).
   Slot totals cover checkout, scratch and cache, not manifests or shared Git metadata.
   The slot owns reused data; `slots[].owner` is the current or last job label. Live counts
   can race and may be `incomplete`. Attribution never proves a tree can be retired.
2. In a **scratch fixture**, provision with `init --slots N --peak BYTES --floor BYTES
   --cache-bytes BYTES [--idle-seconds N]`. This creates a new private `factory/verification-v1`
   or refuses. No idle age eviction by default. N is a positive number of seconds after release.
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
   evicts over-cap cache. Free-space pressure or optional idle age can select an **already
   verified inactive** cache. Neither permits deleting a tree, a lease or unknown output.
   `reconcile --interval-seconds N` repeats in the foreground (still dry without `--apply`).
   The opt-in fleet prover runs non-overlapping passes asynchronously every minute, including
   during proofs (`--reconcile-ms` changes this); no timer is installed on a node.

JSON on stderr includes `reclaimed_bytes`, per-slot `reclaimed` by resource, `refused` reasons,
`transition` (`released` or `recovered`), and `free_bytes`, `reserved_bytes`, `request_bytes`,
`floor_bytes`, `initial_shortfall_bytes`, `shortfall_bytes`. A successful run keeps preflight
facts under `admission` and reports release at top level. Reclamation is a change in allocated
blocks, not a guaranteed free-space delta. Refusal exits 75 on `run`; review per-slot refusals
even on successful inventory passes. Fleet mode reserves stdout for the JSON reply.

The pool is for **trusted, synchronous** proof commands, not a security sandbox. No other
writers, editors, daemonization, nested mounts or lock-bypassing users in these directories.
Only `TMPDIR`/`TEMP`/`TMP` and `CARGO_TARGET_DIR` are disposable; never route durable evidence
there. The cache is sealed by metadata while idle; unexpected changes, nested Git stores,
external hard links, receipt markers, `.pin`, `.wa-pin` and overlapping `clean/pins` block cleanup. Do not change pins during
a run. A crash during checkout or partial eviction may need manual inspection rather than
an unsafe retry. There is **no** branch/worktree retirement: historical cleanup needs separate
ownership, inactivity, draft/pin and exact remote-main ancestry checks and a reviewed dry run.

For process interrupts, `checkout` records intent before Git creates or switches a
checkout, even if only private Git registration survives. `evicting` marks deletion
from a running slot's unsealed cache until idle state is published. Once the lease
is gone, either unfinished phase blocks reuse and cleanup pending manual review;
even a Git error before any visible change can cost a slot. A partially deleted
idle cache still fails its existing seal check. `report` counts surviving files.
A caught deletion error credits the measured block delta if measurable; a later
pass never credits earlier deletions. No power-loss durability guarantee.

Fleet prototype: `scripts/fleet-prove.mjs --verification-state STATE` **instead of** `--tree`,
with an absolute **node-local** `--mirror` already carrying the lane's published `refs/spec/*`.
No transport or remote provisioning. The worker checks the exact ref and SHA, uses scratch
for shard inputs/failure names and returns them to the board before reporting a verdict.
Resource failure returns the claim without a code verdict. No fallback to the legacy tree.

Offline proof: `bash factory/test-all.sh verification-pool` (Linux, `cc`, Git, Node with
`node:sqlite`). The fixed-concurrency fixture compiles and runs two probes at a time, checks
two exact commits, writes a fresh MiB each of cache and scratch per build, and holds both
leases while checking that a third job is refused. It measures after each pair, across two
cache-cap cycles. This is a retained working-set bound under the fixture workload, **not**
a production peak estimate or a bound on Git history, receipts, or external build roots.

## Shared immutable inputs (optional, direct `run` only)

For a **new** pool add `init ... --input-bytes BYTES` (default zero, disabled).
This is one node-wide retained payload budget, separate from `--cache-bytes` per
slot. For example, given a trusted fleet archive and its independently supplied
**archive SHA-256** (not the fleet build store’s compiled-inputs key):

```sh
python3 factory/verification-pool.py --state "$state" run --repo "$repo" \
  --commit "$sha" --owner probe --input "$store/$key.tgz" --input-sha256 "$digest" \
  -- sh -c 'tar -tzf "$WA_VERIFICATION_INPUT"'
```

A command can read `WA_VERIFICATION_INPUT` for the duration of the lease only.
Do not edit, link, move or retain this path. On a miss the supervisor copies a
nonempty regular file within the peak and budget, hashes it, then publishes a
read-only copy. Hits rehash locally without opening the source. Use a reliable
source: hashing and staging serialize admission and reconciliation under the node
lock. No trust, platform compatibility or verdict is inferred from a digest.
Nothing writes to or cleans the upstream store. Queue and fleet callers do not
request inputs automatically.

FIFO eviction by publication skips active leases and pins (`clean/pins` may name
`factory/verification-v1/inputs/DIGEST`). If protected bytes prevent fitting the
new input, admission refuses. Pressure also targets idle inputs after slot GC;
slot idle TTL does not apply. Unknown or altered files, including interrupted
publication or cleanup, can block the pool for manual review. Budget counts
allocated file blocks, not manifests, directories or the temporary staging copy.
Size peak for staging; free space is checked again before launching the command.

`TMPDIR=$PWD bash factory/test-verification-pool.sh` on Linux x86_64, scratch
worktrees, 3 MiB input budget, random 1 MiB files: a cold admission read 1,048,576
source bytes and wrote 1,048,576 payload bytes; simultaneous reuse with upstream
removed read zero upstream and wrote zero, verifying 1,048,576 locally. With the
fixture floor raised above free space, applied GC retained 2,097,152 bytes (one
leased and one pinned), then 1,048,576 after release. Post-GC pinned reuse again
read/wrote zero upstream/staging and verified 1,048,576 locally. See `inputs` in
`report` and `admission.inputs` in `run`: I/O counts are logical bytes through
the cache, excluding command reads, metadata and filesystem write amplification,
not physical device traffic. These are fixture measurements, not live node costs.
