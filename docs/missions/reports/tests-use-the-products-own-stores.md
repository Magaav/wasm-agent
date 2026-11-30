# tests-use-the-products-own-stores

A test builds its store with the product's own setup, never by hand - and a capability is called by a
name the node registers. Four defects shipped in one mission (`deploy-hold-never-fails-our-load`, 23-24/11)
with a green test each, because the test's store or capability was not the one the node uses: attempts=0
fixtures (r2), an injected remover for `host.delete_file` that does not exist (r4b), a lookup read as
`or {}` (r5b), a `claims` table CREATEd in the wrong database (r5c), Lua tables handed to `host.sql_exec`
as parameters (r5e), and two clocks in one fixture (r5g).

Branch `change/tests-use-the-products-own-stores`, base `4615449f`, rebased onto `origin/main` `fe108a8c`
(24/11) before its last run. **This round is slice (f) only** - the `host.<name>` lint against the
registered capability list, which catches r4b's whole class alone. The census of test files (slices a/b),
the rule in the test-conventions doc, the params-contract and clock checks (g/h) are NOT in this branch.

## The slice, in one line

`scripts/test-host-capability-names.lua` refuses any `host.<name>` under `lua/` that is not in the node's
one capability registry, any `host[expr]` it cannot resolve, and any file that rebinds `host` - unless
`scripts/host-capability-names.allow` names that file, that capability and WHY. Commit **a18298bc** - and its
first run against a newer main caught a live defect of exactly this class (**b0b12e05**, section below).

## What was re-measured before writing code

| premise | re-measured (24/11, base `fe108a8c`) | verdict |
| --- | --- | --- |
| the registered capability list is `docs/HOST.md`'s `<-- capability-inventory -->` block | the block has **151** names; `pub const REGISTRY` in `rust/wa-capabilities/src/capabilities.rs` has **152** - `run_state` (capabilities.rs:136) is missing from the block | **wrong as a source**: the check derives from the Rust registry instead. The drift test that compares the two (`documented_inventory_matches_the_live_registry`) is red on `fe108a8c` - see "What is red that this branch did not make red" |
| r4b's `host.delete_file` is still in the shipping tree | no: `lua/core/deploy_pause.lua:794` now explains the fix and calls `opts.remove or host.remove_file` | the class is fixed where it was measured; what is missing is the check |
| the product tree calls capabilities by names that all exist | 2,045 `host.*` accesses in 207 Lua files under `lua/`, of 152 registered capabilities; after masking comments and strings, 27 accesses in 22 files are not answerable by the registry alone | see the census below |
| a text scan is enough to find a capability name | no for `host[expr]` and no for a file that rebinds `host` | both are refused by name rather than passed (rule: unknown is not yes) |

## Census: what the check refuses on this tree, before any allow entry

Run before a single allow entry existed (37 refusal lines, grouped):

| group | files | accesses | why the registry cannot answer | allow entries |
| --- | --- | --- | --- | --- |
| `host[expr]` (a name is a parameter) | 18 | 26 | a text scan cannot resolve a runtime subscript | 18, one per file, each naming the literals its callers pass |
| `host.bus_publish` | 3 | 6 | the bus is a component guest call (`docs/BUS.md`), absent on the native registry | 3 |
| `host.local_tz` | 1 | 2 | a kernel call, not a capability (`docs/KERNEL.md`, "the node's own zone") | 1 |
| `host.model_gateway` | 1 | 2 | the component's capability is documented as not wired yet (`docs/MODEL-GATEWAY.md`) | 1 |
| a file that rebinds `host` | 1 | 1 | `lua/core/provider.lua:614` keeps an upstream HOST NAME in a local called `host` | 1 |
| **total** | **22** | **27** | | **24 entries, 0 refusals** |

The three unregistered names are not defects and the allow-list says why file by file: each is guarded
(`if host.bus_publish then`, `type(host.local_tz) ~= \"function\"`, `type(host.model_gateway) ~= \"function\"`), so
its absence is a named answer and never a skipped step. That is the distinction the lint enforces: r4b was
unguarded and unregistered, which is why it deleted nothing for nine minutes with a green test.

## The check's first catch, on main, minutes old (b0b12e05)

The row was green on its own base. Rebased onto `fe108a8c` it refused one line, and the line was a real
defect of exactly this class, landed an hour earlier with `7b260c0b` (`wa update` follows the install it
asked for):

    host_capability_name_unknown: lua/core/update_follow.lua:62: host.file_exists is not a registered
    capability; an unknown name is nil at runtime, so the call silently skips its work

`exists()` pcall'd `host.file_exists`, which the one registry does not have, so the call raised on EVERY
path, `ok and present == true` answered false, and step 7 - "STILL IN THE BOX: accepted, not yet
performed" - could never run: the follower said "no phase reported yet" where it owed the reader "queued:
the sentinel has not performed it yet". Nothing crashed and no install was skipped; the reader was told
the wrong phase. That is what a nil capability does, and why a comment or a reminder cannot find it.

`scripts/test-update-follow.sh` was GREEN over it: the row asserts the queued line that comes from the
deploy-pending marker and never reaches this helper. After the fix the row still passes (`update follow
ok`, 7 of 7 lines), so the fix is not a behaviour change to what the row pins. `exists()` now asks
`host.path_kind` ("file" | "dir" | "missing" | "other", `rust/wa-capabilities/src/host.rs` - "missing"
exists because `read_file` answers nil for both missing and unreadable) and answers false only for
"missing".


## What the check refuses, verbatim (texts to approve)

    host_capability_name_unknown: <file>:<line>: host.<name> is not a registered capability (did you mean <nearest>?); an unknown name is nil at runtime, so the call silently skips its work
    host_capability_dynamic_access: <file>:<line>: host[...] cannot be checked against the registry; call the capability by its literal name, or add this file to scripts/host-capability-names.allow with a reason
    host_capability_host_shadowed: <file>:<line>: this file rebinds `host`, so its host.* names cannot be checked against the registry; add this file to scripts/host-capability-names.allow with a reason
    host_capability_allow_reason_missing: <path> <name> (<allow>:<line>): an entry says WHY, in at least 12 characters; without it the exception is a placeholder
    host_capability_allow_stale: <path> <name> (<allow>:<line>): this file has no such access any more; delete the entry
    host_capability_allow_duplicate: <path> <name> (<allow>:<line>): already listed on line <n>
    host_capability_allow_entry_unparsed: <allow>:<line>: `<row>` is not `<path> <capability|host[]> <why>`
    host_capability_allow_path_outside_tree: <allow>:<line>: <path>: the check scans lua/, and an entry for another tree exempts nothing
    host_capability_registry_unreadable: rust/wa-capabilities/src/capabilities.rs: <why>
    host_capability_registry_too_short: <file>: <n> capabilities, fewer than 20; a derivation that broke would otherwise pass every call
    host_capability_registry_entry_unparsed: <file>:<line>: no literal capability name in `<entry>`
    host_capability_registry_duplicate: <name> is registered twice (<file>:<line>)
    host_capability_list_failed: <dir>: list_dir answered <answer>
    host_capability_tree_empty: <dir>: no .lua file under it, so the scan checked nothing
    host_capability_read_failed: <file>: read_file answered <answer>; a file that cannot be read is not a file that passed

The row's own verdict line (one deterministic line, counts only, so the core-parity diff can compare it):

    {"accesses":2065,"allow":24,"capabilities":152,"checks":55,"files":208,"ok":true,"paid_calls":0,"unresolved":27}

## Done-criteria of this slice, measured

Each defect was introduced into the shipping tree, the row was run, and the tree was restored (no `git
stash`; each file copied aside and copied back, `git status` clean afterwards). Measured on base
`4615449f`; after the rebases the row re-ran on `fe108a8c` with the same unresolved set (27, 24 allow
entries) and one more file and 20 more accesses (208 files, 2,065), and the whole-tree row's shift is
covered by `scripts/test-fast-rows.sh`.

| introduced | row verdict |
| --- | --- |
| r4b: `local legacy = host.delete_file` in `lua/core/deploy_pause.lua` | `host_capability_name_unknown: lua/core/deploy_pause.lua:796: host.delete_file ...` - **exit 1** |
| a near miss: `host.list_dirs` in `lua/core/memory.lua` | `... (did you mean list_dir?); an unknown name is nil at runtime ...` - **exit 1** |
| a new file that resolves the name: `host[method]` | `host_capability_dynamic_access: lua/core/capname_mutation.lua:2 ...` - **exit 1** |
| r4b's mirror: `host.delete_file = function() end` (a stand-in injected under a name the node does not expose) | `host_capability_name_unknown: lua/core/capname_mutation.lua:1 ...` - **exit 1** |
| an allow entry deleted while its exception stays (`run_failure.lua bus_publish`) | 2 refusal lines - **exit 1** |
| an allow entry that names an access the file no longer has | `host_capability_allow_stale: lua/core/memory.lua delete_file (...): this file has no such access any more` - **exit 1** |

The other three defects the mission exists for are NOT covered by this row and this branch does not claim
them: r2's attempts=0 fixtures and r5c's `claims` table in the wrong database are a table/fixture census
(slice a), r5e's Lua tables as SQL params is the params contract (slice g), r5b and r5g are review/test
shapes. Only r4b - a capability called by a name the host does not have - is closed here.

## Discrimination against the base (the honest row)

`scripts/test-discriminates.sh` runs a branch's added tests against the base's code. This row reads
`scripts/lib/host-capability-names.lua`, which the base does not have, so on the base it dies with
`lua_root_unreadable: .../scripts/lib/host-capability-names.lua` - the script's `new-symbol` verdict ("it
died on code the base does not have"), non-blocking and named. Measured: a scratch worktree of
`origin/main` with only `scripts/test-host-capability-names.lua` copied in answers exactly that line.
There is nothing else it could do: the base's `lua/` is clean of unregistered names today (r4b was fixed
in product code before this check existed), so the evidence that the row discriminates is the mutation
table above, not a red base.

## Wiring (where the row runs)

* `scripts/fast.sh` runs every `scripts/test-*.lua` that `scripts/fast-path.exclude` does not name, so the
  row is in the default fast path; `scripts/test.sh` runs the same Lua set in the gate.
* It is a **never-dropped row** in `scripts/lib/fast-rows.sh` (**a18298bc**): its verdict is over EVERY file
  under `lua/`, so path-based narrowing can never select it - a round that writes a `lua/` file could make it
  red in a run that never ran it (the 21/11 shape, named in that file's header). `scripts/test-fast-rows.sh`
  now asserts the row is in that list (`fast-rows ok (38 checks)`).

## What is red that this branch did not make red

`cargo test -p wa-capabilities capabilities::tests` compares `docs/HOST.md`'s inventory block with
`pub const REGISTRY` in both directions. `run_state` is registered (`capabilities.rs:136`, landed with the
r5 work) and has no row in the block (151 rows for 152 entries, re-measured on `fe108a8c`), so that
test fails on main with `registered but undocumented in docs/HOST.md: [\"run_state\"]`. This branch does not
touch it: fixing it is one documentation row and belongs to whoever owns the r5 landing. It is also why
the check here derives from `capabilities.rs` and not from the document.

## Not verified by this branch

* the core-component parity row (`scripts/test-core-parity.sh`) diffs every fast-path Lua row natively and
  in the guest; this row calls only `host.list_dir` and `host.read_file` and prints counts, so it should be
  identical on both cores - **not run here**, because the brief forbids the full fast path before the G cut;
* the census of `scripts/test-*` files (slice a) and the rule text in the test conventions (slice 1) are not
  in this branch, so a test that CREATEs a product table by hand is still not refused by anything;
* a capability name spelled as a string literal and handed to a resolver (`sql(\"sql_exec_typo\", ...)`) is
  out of reach of a text scan. Those sites are the 18 allow-listed `host[]` files, and their reasons say so.
  Closing that needs a runtime record of every missing `host` index (a metatable on the host table in the
  Lua core), which is a product change and a separate slice.

## Commits

| commit | what |
| --- | --- |
| **a18298bc** | the row, the scanner library, the allow-list, and the fast-path wiring (`scripts/lib/fast-rows.sh`, `scripts/test-fast-rows.sh`) |
| **b0b12e05** | the check's first catch: `lua/core/update_follow.lua` asked for `host.file_exists` (not a capability), so its "queued" phase was unreachable - now `host.path_kind` |
| (this report) | the census, the mutation table and the texts above |
