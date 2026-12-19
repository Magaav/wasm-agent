# The module map

`factory/module-map.json` answers one question: **which module owns this path**. It is data, it is checked, and
it is the foundation the new proof engine stands on (a module is the unit of build, of proof and of deploy).

```bash
node scripts/check-module-map.mjs            # the check: every tracked path belongs to exactly one module
node scripts/check-module-map.mjs --stats    # the measurements: files, churn, hottest paths, boundary gaps
node scripts/test-module-map.mjs             # the row: every refusal below is proven able to fire
```

## Suite coverage, without running the suite

`node scripts/test-module-map-check-names.mjs` is the existing fast core check. `--json` emits the
inventory; `--reconcile FILE` checks a saved `--json` report's **rows** against the current tree, not its
summary counts. A missing, extra, duplicate or changed row fails by ID. The check also drops one entry
from each group in memory and requires the matching refusal. No snapshot is checked in.

- `lua:` is `wa_fast_row_candidates`; those rows and `wa_fast_row_skips` must partition tracked Lua tests.
- `check:` counts names, not command lines. `checksOf` reads command lines only (not quoted prose);
  all drivers for one name stay together. Built-in failure labels are not invocable checks.
- `full-only:` counts tracked test/check/bench files referenced by `scripts/test.sh` minus the fast
  **files**, including the gate's wave, fixture, `tests/*.lua` and UI JS expansions. Repeated invocations
  and platform variants count once. `shared` and `gaps.missingFullFiles` complete the full reference set.
  This is static discovery, not shell evaluation: inline probes, Cargo tests and indirect wrapper children
  aren't inventoried. Extend discovery when changing the gate's loop syntax.
- `engine:` counts tracked JSON files per module's `tests` patterns with a name, tool and expectation.
  A fixture-shaped file outside these claims is not engine coverage. No cache record is evidence here.

`gaps` are advisory: missing map references, selector-only names, excluded or indirectly driven scripts,
missing files and unclaimed fixtures need investigation, not automatic deletion. Integration labels require
whole-node evidence or a component-absence assertion. Single-module Lua assertions without obvious I/O
are **candidates for review only**; imports may still do I/O. All other drivers stay unreviewed. These
labels never select or replace tests and do not establish equivalence or authorize proof reuse.

## What a module is here

A module is a bounded part someone would build, prove or deploy on its own. Its manifest is one entry in the map:

| field | meaning |
| --- | --- |
| `id` | the module's name, unique, lowercase (`outbox`, `wa-host`, `lua-core`) |
| `kind` | `native` (the host, the sentinel, the installer), `wasi-component` (the product's components), `fixture` (test components), `plugin`, `lua`, `shell`, `docs`, `test`, `evidence`, `data`, `ui`, `prompt`, `tool`, `interface` |
| `paths` | the path patterns it owns: a relative path, or a trailing-`/**` glob |
| `wit` | the worlds it exports or imports (`wit/<world>/`) |
| `boundary` | `none` when the module has no seam today - named, not hidden |
| `note` | one line a reader needs, including why a boundary-less module is still one module |

## What it does not own (law 17)

The map does not say what a module **imports**. `Cargo.toml` owns a crate's dependencies, the code owns a Lua
module's `require`s, and a copy of either in this file would drift from it. The check measures the edges from those
owners and prints them (`--stats`); the engine will read them from the same place when it computes an interface
digest. `imports` exists in the schema only for a claim no file can carry, and today no module needs one.

## Refusals

`check-module-map` fails, by name, on: `map_missing`, `map_bad_json`, `map_bad_version`, `map_empty`,
`module_id_malformed`, `module_id_duplicate`, `module_kind_unknown`, `pattern_bad`, `path_unassigned`,
`path_ambiguous`, `module_empty`, `pattern_matches_nothing`, `import_unknown`, `import_cycle`.

Two of them carry the weight:

- **`path_unassigned`** - a new crate, or a new file under `lua/core/`, lands without anyone editing the map, and
  this is what turns that into a named failure. An unowned path is otherwise invisible to every selection rule,
  which is how the old path ran 88 rows for a one-file change and could still miss a row that reads it.
- **`pattern_matches_nothing`** - a renamed or deleted crate must leave the map. A module that no longer exists
  would otherwise keep a digest and a proof key, and every later reading of them is a fiction.

The check fails **closed**: a tree it cannot list is refused (exit 2), never read as "no paths, all fine".

## Adding a module, removing one

Add an entry (or extend an existing one) in the same change that adds the paths, and run the check. Removing a
module is deleting its paths from the map, with the paths themselves. Nothing else names a module: a manifest is
one entry, and there is no second registry to keep in step.

## What enforces this

`scripts/test-module-map.mjs` (14 checks) - wired into `scripts/test.sh` - proves each refusal fires, that this
tree passes, and that a path nobody mapped is refused **on this tree**. The numbers the partition was drawn from
are in `docs/missions/reports/module-map-2026-12-07.md`, and are re-derivable with `--stats`, never hand-copied.
