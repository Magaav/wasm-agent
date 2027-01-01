# The factory on every node: one lane writes main, every node proves

Status 14/12: a working prototype beside the factory, not the lander. Nothing here changes how main is landed
today. Read this before making the fleet lane the thing that pushes main.

## What bounds landing today (measured on main cf2e14cf)

- **280 landings from 30/11 to 14/12**, about 20 a day (peak 43 on 01/12). Median gap 33 min; only 1 gap under
  60 s and 2 under 120 s, so the merge train almost never carries more than one rider. Branch tip to landing:
  median 22 min, p90 60 min.
- **One node does the proving.** Proofs run off the lease, but on the canonical node with `WA_PROVE_SLOTS=2`,
  sharing its cores with the build and with main-health. Under load a proof takes 600-1500 s and health 36 min.
- **What one proof costs**, timed on a 4-core Ubuntu 24.04 box with `scripts/fleet-measure.mjs`:

  | part | wall | summed | note |
  |---|---|---|---|
  | every Lua row + 9 core checks | 320 s | 1087 s | longest item `test-sqlite-busy.lua` 125 s |
  | the 74 checks that start `wa` | 431 s | 1084 s | longest item `esc-stops-pty` 202 s |
  | cold build / warm incremental build | 646 s / 219 s | | 4 binaries, 128 MB |
  | one shard's fixed cost | about 10 s | | `fast.sh` start 7 s, warm checkout 0.1-1 s, build unpack 0.8 s |

- **Red at the lane** was 32% on 13/12 (26 refusals in 82 attempts). Every red proof is a full proof that landed
  nothing. This is the biggest single limit, bigger than node count.

That box had no wasi-sdk (components skipped) and ran as root, so 85 rows were red for environment reasons. The
times above are the shape of a proof, not a verdict on main.

## The design

1. **One lane owns main.** `scripts/fleet-lane.mjs` is the only writer. It builds candidate commits
   (main+A, main+A+B, ...) as deterministic merges (fixed identity, the branch tip's date), so any node rebuilds
   the exact same commit from the same inputs. It pushes main by fast-forward only and stops if main moved under it.
2. **Every node proves.** `scripts/fleet-prove.mjs` takes jobs from a board, checks the candidate out in one warm
   worktree, runs the proof command on its share of the items and posts green or red with the failing names.
3. **The board is exactly-once.** `scripts/lib/fleet-board.mjs`: a claim is a rename, a heartbeat refreshes it, a
   claim nobody refreshed is put back, a verdict is written once (`O_EXCL`) and a late verdict from a node that lost
   its lease is refused. It needs one directory all nodes share; the fabric's queue can replace it later (below).
4. **Speculative prefix trains.** `scripts/lib/spec-train.mjs` proves Q[0..g), Q[0..2g), ... on separate nodes at
   once. The longest green prefix lands in one push. On a red, every prefix inside the red group is proved at once,
   so the culprit is found in one round of parallel proofs instead of a serial bisection.
5. **Shards.** Each candidate's items are split across nodes by measured time (LPT). Two shards nearly halve a
   proof; past three, one long item bounds it.
6. **Build once, anywhere.** `scripts/fleet-cas.sh` keys a build by `wa_compiled_inputs_digest` plus the machine
   kind. The first node to need a build claims it, the others wait and unpack it (33 MB, under 1 s). A Lua-only
   candidate never builds, and main+A+B reuses main+A's build when B changed no compiled input.
7. **Cheap changes first.** Lua-only candidates are proved ahead of compiled ones, with an age bound so a compiled
   change still lands (`batch-class` in the simulator).
8. **Writers pre-prove.** A writer, a Claude session included, runs its own branch's proof before it queues it. The
   lane then trusts that branch to be green more often and builds longer trains. This is what moves the red rate.

## What was measured, and what is projected

Measured on this box:

- `node scripts/test-fleet-lane.mjs`: 14 of 14. Three provers land 7 green branches in queue order, name the 2 red
  and the 1 conflicting branch, nothing red reaches main, every commit that landed is one a node proved, main only
  moves forward. With a prover killed mid-proof the same holds, its job is put back after its lease, and its late
  verdict is refused.
- `--measure` on that fixture: 1 prover 32.7 s, 2 provers 28.0 s, 4 provers 23.8 s, 3 provers with 3 shards
  15.3 s, 4 provers with 2 shards 16.7 s.
- `node scripts/fleet-replay.mjs --count 60`: the last 60 real landings on main went through the lane and three
  provers in 30 s (with a cheap static proof). All 60 landed in order in 10 pushes, and the tree the lane ended on
  is exactly real main's tree. The lane's merge construction agrees with the repository's history.

Projected by `scripts/fleet-sim.mjs` (the lane's own decisions on a virtual clock, with the numbers above):

| red at the lane | policy | nodes x shards | landings per hour |
|---|---|---|---|
| 32% | one at a time | 1 | 5 |
| 32% | train | 1 | 7 |
| 32% | prefix trains | 4 x 2 | 11.8 |
| 32% | prefix trains | 8 x 2 | 14.5 |
| 5% (pre-proven) | one at a time | 1 | 7 |
| 5% (pre-proven) | prefix trains | 4 x 1 | 24.3 |
| 5% (pre-proven) | prefix trains | 8 x 2 | 43 |

Without the shared build store, 4 nodes land 7.6 an hour instead of 8.8. At 6 arrivals an hour, the median wait
from queue to main is 18 min one at a time and 4 min on 8 x 2. Today's demand is 1 to 2 landings an hour, so the
first gain is latency and taking proofs off the one busy node, not throughput.

## Who proves: the nodes

Known from this repository's docs: `avell` (laptop, 16 cores, x86_64), `openclaw` (OCI Ampere, 2 OCPU, 12 GB,
arm64, disk once at 99%), `work` (no Rust toolchain), `nextcloud` and `mail` (unknown). A node proves a candidate
only if its environment fingerprint matches what the proof needs (wasi-sdk for components, lua, its arch's build).
A 2-core node is still useful for Lua-only shards.

**A Claude cloud session** has 4 cores, no inbound network, no wasi-sdk and a disk that disappears with the session.
It writes on `claude/*` branches and pre-proves its own branch before queueing it. It is not a trusted prover of
other people's candidates until it is enrolled like a node, and its proving time is the account's Claude usage.

## Order of work on the nodes

1. Read the real red rate: `node scripts/landing-queue.mjs history --proves`. If it is still near a third, start
   with step 2, which needs no new node.
2. Pre-prove at the writer: the queue takes a branch with its writer's green proof attached, and the lane uses it.
3. Give the nodes one shared directory (NFS, SMB or a synced folder) for the board and the build store.
4. Run `fleet-prove.mjs` on `avell` and one always-on x86_64 node with wasi-sdk; run the lane in shadow mode against
   a mirror of origin for a week and compare its verdicts with the factory's.
5. Split the two long items (`esc-stops-pty`, `test-sqlite-busy.lua`) so a third shard keeps paying.
6. Make the lane the lander: the factory's queue feeds the lane's queue file, the lane is the only writer of main,
   and main-health keeps running beside main.
7. Move the board onto the fabric: a `prove` job kind on wa-queue (docs/FABRIC.md) so no shared directory is needed.

## A proof from another node is trusted only by its signature (land-free-fleet, 15/12)

`scripts/lib/remote-proof.mjs` is the trusted half of "every node proves":

- **proveOnNode**: a node proves the exact tip of a branch in its own checkout and signs the record with its
  `node.key` (`wa vault fleet sign-proof`, envelope `wa-proof-v1`, `rust/wa-vault/src/fleet_proof.rs`). A node
  without the toolchain the proof needs refuses by name (`toolchain_missing:cargo on work`) instead of proving red.
- **admitRemoteProof**: the lane admits a request only on a proof whose signature verifies against the key the
  fleet-key-signed mesh roster carries for that node, and only when that node is a master there
  (`wa vault fleet verify-proof`, through `Roster::read_signed`). The unsigned rendezvous answer (`wa nodes --json`)
  is cross-checked, never trusted alone; a guest, a tampered record, a forged key, a lying rendezvous, another tip
  and an unsigned roster are each refused by name.
- **casLand**: main moves by compare-and-swap (`git push --force-with-lease=refs/heads/main:<the main merged on>`);
  a lost race re-merges on the new main, a conflict is a refusal, nothing is forced.

Row: `check land-free-fleet-remote` (two scratch nodes prove and land in parallel, no operator verb).
Not wired yet: the lane runner still admits on local proofs only; `remote-proof.mjs` is the library it calls next.

## Not done yet

- The lane is not wired to the factory's queue or to main-health; it reads a queue file.
- The board needs a shared filesystem; `fleet-cas.sh` claims assume `mkdir` is atomic on it.
- Interaction reds (two branches green alone, red together) are found by the prefix proof, but the simulator does not
  model them.
- Flaky rows count as red; one retry on another node before ejecting is the obvious next step.

## Shadow dispatch over WA capabilities (F6)

`factory/fabric-dispatch.py` is an opt-in producer for one side-effect-free job kind:
compile UTF-8 Factory Python sources for syntax, **without executing them**. Linux,
Python 3.10+, Git; no clone, shared board, installation or service on the peer.
Use a private local SQLite file per producer, shared by its dispatcher processes.
Only send source approved for that peer: the manifest (including source) travels in
WA bash command arguments and may be logged. Peer answers are **untrusted** shadow
evidence, not signed proofs. Nothing reads them to admit, merge, push or release.

```bash
wa nodes --json                       # select the exact bash-capable peer ID
peer=...                              # 32 lowercase hex digits
D=$(mktemp -d)
f(){ python3 factory/fabric-dispatch.py "$@"; }
f probe local "$peer" > "$D/pins"
cat "$D/pins"                         # review; keep approved pins, don't refresh on retry
id=$(f submit "$D/db" "$D/pins" "$(git rev-parse HEAD)" factory/verification-pool.py)
f run "$D/db" "$id" local
f replay "$D/db" "$id" "$peer"
```

- Submission hashes canonical JSON including full commit, ordered-by-path Git blob contents,
  worker SHA-256, resources and the approved per-target platform, Python build and
  executable/libpython digests. Max 60,000 bytes before transport encoding. Changing
  inputs makes another ID. A different worker revision refuses old jobs; retain the
  producer checkout. `local` uses a subprocess, remote uses `wa call ID bash`.
  Both probe before dispatch and recheck pins in the worker. No implicit fallback.
- One 30-second lease reserves the job and one exclusive target slot (one CPU,
  128 MiB address space, five CPU seconds). Worker checks available memory and
  applies affinity and rlimits. Accounting is within this DB, **not** host-wide
  isolation or F5 workspace admission. No checkout or build cache is involved.
- On lost response or producer crash, retry `run` with the same DB and ID after
  expiry, on any approved target. The next take sweeps expired reservations.
  Producer wall clock only; no heartbeat for this bounded job. Token, node, ID and
  unexpired lease fence settlement even before reclaim. `replay` actually reruns,
  appends evidence to `history`, and compares failed filenames against the immutable
  first result. Red, drift and refusal exit nonzero. Execution may repeat; never
  use this for effectful commands. This is not a new kernel queue or a live lane:
  migrating to `wa-queue` should replace the local shadow ledger, not stack leases.

`bash factory/test-all.sh fabric-dispatch` is offline. Explicit live check:
`python3 -B factory/test-fabric-dispatch.py --peer "$peer"` also withholds a real
reply, closes the database, waits out a shortened lease, recovers on the other node,
rejects the delayed answer and replays on the first, in both directions. This
simulates reply loss, not a node outage. Verified on Avell (Linux x86_64, Python
3.14.10) and apps-vnic (Linux aarch64, Python 3.10.12); the separate CLI example
at commit `64c868d4b42ff194b77a630bd708b3fd7dcc3bad` matched with no failed files.

## Signed shard comparison (F8, opt-in shadow only)

This runs the **F6 syntax workload only**, not arbitrary candidate commands or the
landing suite. Same source disclosure, platform, size, slot and lease limits as F6.
Also requires `wa vault fleet sign-proof` on each peer and `verify-proof` locally,
with a signed mesh roster and master signers. Map WA target IDs to their reviewed
roster names; IDs and names are not interchangeable. From the repository root:

```bash
D=$(mktemp -d)
C=$(git rev-parse HEAD)
shadow(){ python3 -B factory/shadow-shards.py "$D/db" "$C" "$@"; }
shadow measure factory/fabric-worker.py factory/fabric-dispatch.py > "$D/times"
# Set a and b to approved WA target IDs, first and second to their roster names.
python3 factory/fabric-dispatch.py probe local "$a" "$b" > "$D/pins"
printf '{"%s":"%s","%s":"%s"}\n' "$a" "$first" "$b" "$second" > "$D/signers"
cat "$D/pins" "$D/signers" "$D/times"   # review before sending
shadow compare "$D/pins" "$D/signers" "$D/times" > "$D/report"
```

The reviewed TSV is the **entire requested scope**: path, tab, positive integer
nanoseconds (local wall including probe and process startup). Reuse it for stable
partitions. Longest first, path breaks ties; least loaded shard, lower index on
ties. Sorted target IDs take one nonempty shard each until files run out.

Local checks run first on exact Git blobs. Peer replays run concurrently. Only a
verified `factory.shadow.v1` record covering the exact file list, commit and F6
reply (including manifest digest and fresh lease token) counts. On missing or
invalid evidence, wait out outstanding leases and rotate once. Signed reds are
results, not retry opportunities. Inspect `shards[].attempts` for losses and
`local_failed` vs `failed` for drift. Missing evidence gives `complete:false`,
`matches:null`; only complete matching greens exit zero. Preserve the JSON report
for envelopes; the F6 history alone is **not** signed evidence. Restart a lost
comparison as a fresh run. Nothing consumes this report for landing; no second
main writer, queue, service or workspace is enabled.

`bash factory/test-all.sh shadow-shards` uses scratch Git and real F6 workers with
fixture WA transport, signing and verification. It does not demonstrate live peer
availability or roster trust.

## Signed shadow build results (F9)

`factory/fabric-artifacts.py` is an opt-in store for fabric **build** workers,
not a cache of proof verdicts. It does not change the unsigned syntax job above,
the lane or the legacy fleet store. Requires Linux, Python 3.10+, `wa` with the
signed fleet roster, and a dedicated private directory shared by cooperating
workers under one UID, with coherent cross-host `flock` and atomic rename.
A synced folder is not sufficient. Use trusted worker code, not a candidate's
scripts, to publish a successful build and to consume results.

```bash
a(){ python3 factory/fabric-artifacts.py "$store" "$@"; }
a init 1073741824                     # once, new directory; retained bytes
# Worker A: after building from immutable inputs with the pinned toolchain
a put inputs.lock tools.lock build.tgz "$roster_name"   # prints key, sha256, evicted
# Worker B: supply its own expected locks, not locks downloaded with the result
a get inputs.lock tools.lock fresh.tgz                 # prints hit, signer and sha256
a pin "$key"                          # optional retention; a unpin "$key" releases
```

- Key = SHA-256 of canonical JSON containing the two file SHA-256s and local
  OS, machine, byte order and detected libc/version. Locks are nonempty opaque
  bytes supplied independently by each build wrapper. `inputs.lock` must cover
  all source and dependency content, command, flags, environment, target/CPU
  features and output selection. `tools.lock` must identify the actual compiler,
  linker, SDK, sysroot and runtime by content. Recompute from local inputs or
  enforce immutable pinned images; **do not use** for unmodelled builds. The store
  cannot detect incomplete locks or a trusted publisher lying about a build.
- `put` signs the fingerprint and payload SHA-256 with `wa vault fleet sign-proof`
  under a distinct `wa-fabric-artifact-v1` record kind. Both publication and every
  hit require `verify-proof` (current signed roster, master signer), exact record
  and matching bytes. `get` links a private verified copy to a new local path;
  it never unpacks or runs it. Exit 1 means miss; 2 means refusal, including a
  corrupt entry or conflicting publication. Use a fresh private destination
  outside the store. The returned payload digest can feed the verification
  pool's `--input-sha256` with that copy as `--input`.
- Publication serializes with pin changes and reader admission. Oldest mtime
  first, skipping pins and open reader locks; insufficient room refuses before
  eviction. Copies are independent after fetch. Budget includes proof headers
  and payload lengths, not filesystem overhead or one temporary staged result.
  Reserve extra space for staging. Interrupted writes may leave unknown entries
  that block publication for manual review. No background cleanup.

`bash factory/test-all.sh fabric-artifacts` exercises local processes sharing
scratch storage with a **fixture vault**, not live peers or a real master key.

## Post-GC input cost (F7)

One local slot, three synthetic inputs, 32 MiB input cap. Run from the repo
root on Linux with Python 3.10+, Git and GNU `sha256sum`:

```bash
(
  set -eu
  D=$(mktemp -d /tmp/f7.XXXXXXXX)
  trap 'rm -rf -- "$D"' EXIT
  env -i PATH="$PATH" HOME="$D" TMPDIR="$D" python3 -IB factory/measure-verification-inputs.py
)
```

Example scratch run, bytes (cold row sums three admissions' I/O):

| Phase | Retained length | Allocated | Source read | Staged write | Local rehash |
|---|---:|---:|---:|---:|---:|
| Cold set | 24117361 | 24129536 | 24117361 | 24117361 | 0 |
| Warm lease | 24117361 | 24129536 | 0 | 0 | 12582917 |
| Pressure, pinned + leased | 20971542 | 20979712 | 0 | 0 | 0 |
| Released, pinned only | 8388625 | 8392704 | 0 | 0 | 0 |
| Post-GC pinned hit | 8388625 | 8392704 | 0 | 0 | 8388625 |

Only the fixture floor is raised. The worker checks the leased digest after
idle eviction; the pinned hit runs without its source. Allocation is payload
`st_blocks * 512`, not free-space change or peak; rounding, compression and
shared extents can change it. Logical pool counters exclude worker reads,
metadata and fixture setup. They do not measure physical device I/O.

## Paired benchmark and promotion gate (F10)

**Keep local authority.** Avell, Linux x86_64, Python 3.14.10, Git 2.56.1:
three historical merges × four repetitions per cell. Real Git, F5 input cache,
F6 workers and ledger, F8 scheduling and comparison. Two concurrent **fixture**
peers on this one host (test WA CLI and digest tags, no network, master keys
or roster). These are syntax checks, **not** the landing suite or a live
multi-node speedup. The extra shadow work more than doubled median elapsed time.

| path / cache | proof ms median / p90 | integration ms median / p90 | end to end ms median / p90 | completed/s | peak KiB | paired parity |
|---|---:|---:|---:|---:|---:|---:|
| local cold | 335.4 / 1019.2 | 3.81 / 5.42 | 338.7 / 1023.0 | 1.99 | 296 | 12/12 |
| shadow cold | 763.1 / 1563.0 | 3.59 / 4.33 | 767.9 / 1566.4 | 1.04 | 296 | same pairs |
| local warm | 340.6 / 485.7 | 3.88 / 5.20 | 345.9 / 489.3 | 2.70 | 256 | 12/12 |
| shadow warm | 763.9 / 1153.0 | 3.65 / 5.48 | 769.1 / 1156.5 | 1.28 | 256 | same pairs |

Reproduce from the repo root (fixed measured F8 timings in ns):

```bash
D=$(mktemp -d)
C=b98c1942e6dd86b0153301d78f91085f4db5c081
printf 'factory/fabric-worker.py\t61403398\nfactory/fabric-dispatch.py\t71893110\nfactory/verification-pool.py\t75947054\n' > "$D/times"
python3 -B factory/bench-shadow.py --fixture --times "$D/times" --rounds 4 \
  $(git rev-list --first-parent -3 "$C") > "$D/report"
```

For explicitly approved live probes only, replace `--fixture` with
`--wa "$D/pins" "$D/signers"` after F8 review above. Approve **every revision**
of every source sent, reserve peers exclusively (private DB per arm, no global
slot coordination), retain JSON including envelopes privately. No fallback.

- Alternate arm order. From prepared inputs, time `git merge-tree --write-tree`
  on the two parents, requiring the historical tree (scratch object writes,
  no ref update). This measures integration wall time,
  not queue, checkout, lease or push. Then time proof: identical F6 manifests,
  partition and serial local phase; shadow additionally pays for all parallel
  signed replays, retries and verification. End to end is both phases per
  candidate, excluding initial Git blob export, setup, report and teardown.
- Each arm starts cold with a fresh F5 pool and SQLite DB. Warm repeats in place.
  The benchmark feeds immutable manifests through F5's input routine under lock
  and asserts miss then rehashed hit for every shard. Always re-prove; no verdict
  reuse. This adapter is benchmark-only: no full pool admission, F9 build,
  OS page-cache flush or peer cache control. Peak = largest sampled allocation
  in the producer scratch tree (inputs, pool, ledger and Git overlay, `st_blocks`
  every ~5 ms plus boundaries); short spikes, external Git objects, CLI temporary
  files and remote disk aren't covered. Not an admission budget.
- Median and nearest-rank p90 across attempts. Serial throughput = complete
  verdicts / summed end-to-end seconds including misses. All 24 pairs green;
  compare exact manifest IDs and failed paths against both local runs. Exit
  nonzero on missing evidence, drift or errors; matching red is parity, **not**
  approval. `bash factory/test-all.sh shadow-shards` also exercises red parity.

### Before any promotion

1. Keep dispatch opt-in, one local writer, no remote admission. After approval,
   shadow one pinned peer, then two on a mirror. Require a separate full-scope
   implementation and at least seven days and 100 distinct paired candidates
   per cache state including compiled changes, known reds and retry/loss drills.
   Record live queue-to-result, integration, all-node disk including staging and
   sustained throughput under matched load. This fixture cannot qualify.
2. Require 100% complete exact parity, no trust or lease violations, floors
   and caps respected on every node, ≥20% lower median and p90 end-to-end,
   no proof/integration p90 regression and ≥20% higher throughput in both
   states. Require operator review and separate authorization before a canary.
3. Stop new remote work immediately on any drift, incomplete result, pin,
   signature, lease or budget failure, or if a rolling 100-pair window misses
   the performance gates. Keep local-only proofs, drain or fence outstanding
   leases, preserve reports, quarantine suspect inputs and re-prove affected
   candidates locally. Requalify from shadow before retrying; never push a
   remote verdict or change main to roll back this experiment.
