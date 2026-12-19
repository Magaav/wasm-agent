# land-free-fleet - landings scale past one laptop (Victor 15/12: "seems a nice direction")

Goal: raise landed-per-hour from the measured ~3.2/h (15/12 15:56-18:08 on avell, after land-free) toward the
factory target of 10/h, without a person and without a lease, and let other nodes do the proving.
Base: change/fleet-lane-proto (the #205 fleet-lane prototype: docs/FACTORY-FLEET.md, scripts/fleet-*.mjs,
scripts/lib/fleet-board.mjs, scripts/lib/spec-train.mjs). It is landing now; merge origin/main whenever it lands.

## Measured 15/12 (avell, 16 cores, 31 GB)
- prove slots on main = max(2, round(cores/5)) = 3 (scripts/lib/prove-budget.mjs); door slots 2 (door-slots.mjs);
  the lane lands ONE train at a time, TRAIN_MAX 6 (scripts/lib/landing-queue.mjs), but TRAIN_ALONE sends any branch
  touching landing-queue/ship-check/required-rows/fast/fast-rows/ship-select/rust-reach/wa-sentinel/deploy.sh alone.
- proof wall time by overlap over 359 records: 1 -> 625 s median, 2-3 -> 812 s, 4-6 -> 1417 s, 7+ -> 3876 s.
  So more prove slots on this laptop do not raise throughput (~13 proofs/h at 3 is near the peak).
- the land step's fixed cap (30 min; 60 min for some plans) threw away whole landings: item 17 capped 2x at 30:00,
  PQ (6a3f93cd) capped 3x at 60:00 and was rejected; each re-queue repeated the same timeout.
- most of 15/12's branches rode alone (they touched the factory), so trains rarely carried more than one.

## Items (one commit each, each with a row that FAILS on the base and passes on the fix)
1. CAP FROM THE LEDGER. The land cap for a request is derived from the measured check time of its plan (the ledger /
   proof records: p90 x a margin, floor and ceiling named in one place), not a fixed 30/60 min; the re-queue after
   an environment cap rejection uses the measured time, and says the cap it used and why. Row: a plan whose
   recorded p90 exceeds 30 min gets a cap above it; an absent record falls back to the current fixed cap by name.
2. ORDINARY BRANCHES RIDE FULL TRAINS. Measure first (from the queue journal of 15/12) how many requests were sent
   alone and why; then narrow TRAIN_ALONE to the paths that really must land alone (the lane's own runner and
   admission, deploy.sh, wa-sentinel), and keep every other request eligible to ride a train of up to TRAIN_MAX,
   checks run once on the merged tip, a red rider bisected out (keep the existing train semantics). Row: two
   ordinary branches and one landing-path branch -> the two ride one train, the third alone.
3. OTHER NODES PROVE (the prototype's direction: one lane writes main, every node proves). Make it real for one peer:
   a node with the toolchain proves a branch in its own checkout and returns a proof record signed with its node
   key (wa-mesh identity); the lane on the main-writer node admits a request on a verified remote proof of the exact
   tip (signature, node is a master in the signed mesh roster - reuse wa-vault's read_signed / overlay checks, never
   the unsigned rendezvous /nodes), and merges with a compare-and-swap on main (scripts/fleet-cas.sh). A node
   without the toolchain refuses by name (measured: work = 4 cores, no cargo). Fixture: two scratch nodes + a
   stub remote prove and land in parallel; then ONE real measurement on avell + one peer if a peer has a toolchain
   (check: wa nodes; remote bash 'cargo --version; nproc'), else say which peer lacks what.
4. MEASURE. REPORT.md: landed-per-hour before/after on the 15/12 journal replayed through the new rules (the
   prototype has scripts/fleet-replay.mjs and fleet-measure.mjs), and the wall time of N parallel proofs local vs
   remote.

## Rules
- Obey ARCHITECTURE.md laws (17 one owner, 21 lean: delete what this supersedes, e.g. the fixed cap constants).
- First commit: this brief as docs/missions/land-free-fleet.md and a QUEUE.md row ("land-free-fleet | running |
  Victor 15/12").
- Do NOT edit what another branch owns without merging it first: change/factory-root-again (Claude Code seat) is on
  main; read docs/FACTORY.md landmines before touching the lane.
- Run rows with WASM_AGENT_PROVENANCE and WASM_AGENT_IN_TURN unset. Commit locally; prove with `wa factory land
  change/land-free-fleet` is the coordinator's job - do NOT push or land. No full suite.
- Security: a remote proof is trusted only by signature against the SIGNED roster (the G36/PQ review lesson 15/12).

## Done when
- items 1-3 each have a row red on the base and green on the fix; the fixture lands two requests in parallel from
  two scratch nodes with no operator verb; REPORT.md has the before/after numbers and what was not measured.

