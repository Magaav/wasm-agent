# The module map - phase 0 (07/12/2026)

The first deliverable of the ground-up rebuild (the mission in `factory-ground-up.prompt.md`): before any engine
code, every source path had to belong to exactly one module, and an unowned path had to be impossible.

Measured on `avell`, tree `change/module-map` from `origin/main bcdd829cf`, with
`node scripts/check-module-map.mjs --stats`. Nothing in this report is asserted; all of it is re-derivable.

## What landed

| file | what it is |
| --- | --- |
| `factory/module-map.json` | the partition: 123 modules, their paths, their worlds, the boundary-less ones named |
| `factory/module-map.md` | the short form: what the map is, what it does not own, how to add or remove a module |
| `scripts/check-module-map.mjs` | the one owner of path -> module: refuses 14 named defects, prints the measurements |
| `scripts/test-module-map.mjs` | the row: 14 checks, each refusal proven able to fire, plus this tree |
| `scripts/test.sh` | one row added: `node scripts/test-module-map.mjs` |

## The partition

- **6,057** tracked paths, **123** modules, **0** unassigned, **0** ambiguous.
- By kind: native 60, wasi-component 22, fixture 18, data 5, plugin 3, lua 2, shell 2, docs 2, test 2,
  evidence 2, tool 2, interface 1, ui 1, prompt 1.

Largest modules (files, then file-changes in the last 300 commits):

| module | kind | files | changes/300 | files changed |
| --- | --- | --- | --- | --- |
| `factory-shell` | shell | 1,784 | 375 | 168 |
| `lua-core` | lua | 234 | 147 | 43 |
| `docs` | docs | 714 | 17 | 9 |
| `wa-sentinel` | native | 45 | 10 | 6 |
| `wa-capabilities` | native | 82 | 7 | 5 |
| `prompt` | prompt | 7 | 5 | 2 |
| `vault-server` | native | 9 | 5 | 1 |
| `media` | wasi-component | 1,375 | 0 | 0 |

`media`'s 1,375 files are **1,358 vendored crates**; its own source is 5 files. A digest keyed by "everything
under the crate" would hash a vendor tree nobody edits, so the impl digest must be taken over the module's own
sources - a decision for phase 1, recorded here because this is where the number was found.

## The number that decides the rebuild

Of **576** file-changes in the last 300 commits:

- `factory-shell` 375 (65.1%) and `lua-core` 147 (25.5%) = **522, i.e. 90.6%**, sit in two modules that have
  **no seam today**;
- **110 of the 123 modules (89.4%) did not change at all** in 300 commits, so blast analysis over the Rust half
  already buys almost everything - the cost is in the two boundary-less trees, not in the crate graph.

Hottest paths (file-changes in 300 commits): `scripts/fast.sh` 31, `lua/core/chat.lua` 11, `scripts/deploy.sh` 9,
`lua/core/mcp.lua` 9, `scripts/test-lane-owner.mjs` 8, `lua/core/init.lua` 8, `lua/core/server.lua` 8,
`scripts/upgrade.sh` 8, `scripts/lib/rollback-pair.sh` 8, `lua/core/land.lua` 7, `scripts/lane-owner.mjs` 7,
`scripts/test.sh` 7.

## Imports, measured where a file owns them

**127** dependency edges among modules, read from each crate's `Cargo.toml` (`--stats` prints all of them).
Fan-in, the modules most changes would propagate through:

| module | imported by |
| --- | --- |
| `wa-host-support` | 12 |
| `wa-sqlite` | 7 |
| `wa-queue` | 7 |
| `wa-kernel-runtime` | 6 |
| `wa-features` | 6 |
| `wa-operation` | 6 |
| `wa-grant-policy` | 6 |

The largest fan-out is `wa-capabilities` (27 edges) and `wa-kernel-runtime` (15): these two are the host-side
join, so they are the last place a digest may be allowed to churn.

**`lua-core` has no measured imports**, and that is the finding, not a gap in the measurement: 234 files with no
seam cannot say what they import, because nothing declares it. Phase 4 splits it behind WIT; until then a change
anywhere in it re-proves all of it.

## Paths that have no boundary today (named, not hidden)

| module | files | what is owed |
| --- | --- | --- |
| `factory-shell` | 1,784 | the legacy factory and every row it runs; deleted in phase 6, not split |
| `lua-core` | 234 | the monolith: split behind WIT in phase 4, most-changed files first (`chat.lua`, `mcp.lua`, `init.lua`, `server.lua`, `land.lua`) |
| `interfaces` | 4 | two worlds with no consumer today: `wit/agent-control`, `wit/landing-queue` |

Correction to the brief: it says the Lua core is 239 files in one tree. Measured: **234** under `lua/core/`
plus 1 under `lua/vendor/` = 235 tracked Lua files.

## What this does not settle

- This is path -> module **only**. There is no impl digest, no interface digest, no proof key and no store yet:
  phase 0 fixes the unit, phase 1 gives it a digest and a record.
- The map says a world belongs to a module (measured: who includes it today). It does not normalise that world or
  decide what belongs in its interface digest. `wit/agent-control` and `wit/landing-queue` have no consumer, so
  their "owner" is a placeholder and the engine must refuse to digest a world nobody uses rather than guess.
- Churn here counts *file touches in this repository's history*, not the blast a change causes. It ranks the work;
  it is not the plan.

## Next (phase 1)

One pilot module (`tz` or `outbox`), and the engine around it: the manifest reader over this map, the three
digests, the content-addressed store, the planner, the runner that loads the component in-process, and the proof
record. Its judge is already written down: a deliberate break inside the pilot turns red only the pilot's proof,
a break of its interface turns red it and its direct dependents, and asking for the same digests twice costs
nothing.
