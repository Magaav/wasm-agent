# adoption-carries-every-field

Branch `change/adoption-carries-every-field`, base `bd37681f`, worktree
`/home/victor/Work/missions/adoption-carries-every-field/wt`. Priority 1, after G. Nothing pushed.

Commits (both on this branch, this report's only claims rest on them):

| commit | what it implements |
| --- | --- |
| `801a8239` | a field's rule travels with the field: `tools.lua` `field_refusal`, asked by the bash handler, the `operation` start arm and `server.lua`'s adoption wrapper (`adopt_bash`) |
| `356ce78b` | `scripts/test-bash-field-parity.lua` (local / peer / adopted, per declared field) + its row added to the fast path's always-run list (`scripts/lib/fast-rows.sh`) |

## 1. Re-measured first: which premises held, which did not

The brief's two facts, measured at `bd37681f`:

| premise | measurement | verdict |
| --- | --- | --- |
| the refusal is in `lua/core/tools.lua` | `peer_bash_field_not_adoptable` is answered by `adopt_bash` in `lua/core/server.lua` (`:1359` at base); `lua/core/tools.lua` only carries the operation schema it consults | **wrong file** |
| "adoption can't carry every bash field, so the branch refuses" | at base `bash` declares `command, cwd, stdin, timeout_seconds` (`lua/core/tools.lua:503-506`) and `operation` declares all four (`:507-518`), so the guard's `properties[key] ~= nil` held for every declared field: the refusal was already unreachable for a declared field, and `scripts/test-tool-args-parity.lua` section 3 forces it only by stripping `stdin` from the schema | **stale** (fixed by `86399e56`) |
| "stdin working with budget_ms" is the ask | already true at base: `scripts/test-bash-stdin.lua` section 7 runs `cat` through `wa_peer_dispatch` with `budget_ms` and reads `hello` back (row added by `86399e56`, touched by `f0bb518a`; re-measured here: 11 checks, 0 failed) | **already done** |

What was still false is one level in, and only the real executor shows it: the field TRAVELLED, its
RULE did not. `adopt_bash` hands the call to `operation start`, a different handler, and the rules for
`stdin` and `timeout_seconds` were written only in the `bash` handler. Measured on `bd37681f` with the
tree's own binary and the base Lua (`/tmp/wt-adoption-base`), the same call on three routes:

```
                                       local (= peer, no budget)        adopted (budget_ms)
bash {command="cat", stdin=5}          invalid_stdin, effect none  ->   RAN `cat`, code 0, ok
bash {command="cat", stdin=<1048577>}  stdin_too_large (bytes, max) ->   RAN, the text was fed
bash {command="printf t", timeout_seconds=0}  invalid_timeout_seconds -> RAN under the 900 s ceiling
```

The third is `adopt_bash`'s own clamp (`seconds = wa_adopted_ceiling_seconds()`, `lua/core/server.lua`):
`tonumber("0")` is not `> 0`, so the caller's invalid value was replaced by the node's ceiling and the
command ran with a deadline the caller never asked for - "a silently shortened bound is a misleading
result" applies to a silently substituted one too.

## 2. The rule lives once (`801a8239`)

`lua/core/tools.lua` gains `field_refusal(args)` next to `STDIN_MAX_BYTES`: `invalid_stdin`,
`stdin_too_large` (with `bytes` and `max_bytes`) and `invalid_timeout_seconds`, the same names and
shapes the model already knew. Three callers, one rule:

1. the `bash` handler (its two inline blocks replaced, not loosened: same names, same extra fields);
2. the `operation` start arm, because an adopted bash call lands there - `stdin` and
   `timeout_seconds` are declared by that tool, so its own declared bound (maxLength 1048576) is now
   enforced instead of decorative;
3. `server.lua` `adopt_bash`, BEFORE the ceiling clamp, because that is the one place a caller's field
   is rewritten.

No new refusal code was invented, so `lua/core/refusal_codes.lua` still maps all three to `tools.lua`
(`scripts/test-refusal-contract.lua`: 17702 checks passed, run singly on this branch).

## 3. The parity row (`356ce78b`)

`scripts/test-bash-field-parity.lua`, 69 checks, run against the REAL executor (real `host.operation`,
real commands, its own scratch home): for every field `bash` declares, a local call, a peer call
(`wa_peer_dispatch` without `budget_ms`) and an adopted call (with `budget_ms`) compared by the effect
they produce - the same answer, or the same refusal by the same name with nothing run (a refused case
would write a marker file, so "it did not run" is observed, not assumed). It also fails, by name, when:

* a field `bash` declares has no case in the row (a new field would otherwise land uncovered);
* a field the row names is not declared by `operation` - i.e. the adoption could not carry it, which is
  exactly the state that made `peer_bash_field_not_adoptable` reachable in principle;
* a case names a field `bash` no longer declares (a stale row that proves nothing);
* any route answers `peer_bash_field_not_adoptable` or `operation_unknown_field` for a declared field.

Discrimination (`scripts/test-discriminates.sh` rule, verified by hand the same way): with only this row
copied into a base worktree (`git worktree add /tmp/wt-adoption-base bd37681f`) and the base Lua, the row
is **6 of 69 failing** - the three divergences above, on the adopted route. On this branch it is
**69 of 69 passing**. It is wired into the fast path in `scripts/lib/fast-rows.sh`
(`wa_fast_core_rows`), because it is quantified over "every field `bash` declares" - a namespace other
rounds extend - so a round that adds a field has to run it.

## 4. What the model reads: exact bytes

Nothing the model reads was renamed. The three answers on the adopted route are now the ones the local
route already gave, verbatim:

```json
{"error":"invalid_stdin","effect":"none"}
{"error":"stdin_too_large","bytes":1048577,"max_bytes":1048576,"effect":"none"}
{"error":"invalid_timeout_seconds"}
```

## 5. Texts to approve (verbatim, from the diff)

1. No model-facing string was added, removed or reworded: the three refusal codes and their extra
   fields above are the ones `bash` already answered, now also answered on the adoption route. The
   schema text of `bash.stdin` and `operation.stdin` is unchanged (`git diff bd37681f..356ce78b --
   lua/core/tools.lua` shows comments and code only).
2. Operator-facing: no new text. The comments in the diff are for reviewers, not for a prompt.

## 6. State of the rows (measured on this branch)

Run singly with the branch's own binary
(`/home/victor/wasm-agent/target/m-adoption-carries-every-field/release/wa`, build `356ce78b`, "fresh:
built from this tree"), each with its own scratch `WASM_AGENT_HOME` under `GATE_ROOT`:

| row | verdict |
| --- | --- |
| `scripts/test-bash-field-parity.lua` (new) | 69 checks, 0 failed |
| `scripts/test-bash-stdin.lua` | 11 checks, 0 failed |
| `scripts/test-tool-args-parity.lua` | 976 checks, 0 failed |
| `scripts/test-tool-arguments.lua` | 32 checks, 0 failed |
| `scripts/test-no-silent-stops.lua` | ok, 154 checks |
| `scripts/test-refusal-contract.lua` | 17702 checks passed |
| `scripts/test-remote-field-support.lua` | 13 checks, 0 failed |
| `scripts/test-remote-pending.lua` | 90 checks, ok |
| `bash scripts/test-fast-rows.sh` (judges the list I edited) | fast-rows ok, 37 checks |
| `lua5.4 scripts/gen-refusal-codes.lua --check` | 610 codes from 110 modules, up to date |

The narrowed fast run's verdict is in section 8.

## 7. What I could not verify, and did not do

* `main` moved on this node while the mission was paused for an install: `~/.local/bin/wa` is now
  `0d8657e5`, and my base is `bd37681f`. The measurements in section 1 were taken with the binary that
  was installed at the time (`bd37681f`, "wasm-agent v0.1.2 · vbd37681f"), and every row verdict in
  section 6 with this branch's own build. No rebase was attempted.
* I did not change the node's adopted-command ceiling (`MAX_ADOPTED_SECONDS`, 900 s) or the clamp for
  a VALID `timeout_seconds`: a caller asking 3600 s through adoption still gets the ceiling, and the
  handle says so. That is this node's policy, it travels with the answer, and the brief did not ask
  for it to move - but it is a deliberate difference from the local route, not parity, and I am naming
  it rather than hiding it.
* `bash` and `operation start` still differ on an out-of-range `timeout_seconds` reached DIRECTLY
  (not through adoption): `bash` answers `invalid_timeout_seconds` (`tools.lua`), a direct
  `operation start` is refused earlier by the argument validator as `invalid_operation_budget`. An
  ADOPTED call never sees that, because `adopt_bash` now refuses first with the bash name - so the
  three routes agree, which is what this mission measures. Unifying the two validator texts is a
  separate change with its own texts to approve.
* The Windows stdin refusal (`stdin_unsupported_on_this_platform`) is untouched and not run here.
* No FACTORY.md / HANDOVER.md text was written (proposal only, section 9). No factory script was
  edited.

## 8. The narrowed fast run

`flock -o ~/Work/missions/.suite.lock env WA_FAST_ROWS=/tmp/rows-adoption.txt bash scripts/fast.sh`, on
this tree (`6d825013`), binary built from this tree by the run itself:

```
fast: narrowed by the landing plan (/tmp/rows-adoption.txt): 35 of 365 Lua rows; the never-dropped core
      rows are included, and every contract check below still runs
fast: lua 35/35 passed (58 excluded: scripts/fast-path.exclude)
fast: rust - no crate touched
fast result FAILED (133 checks, 3 failed, 0 skipped)
```

The 25 always-on core rows and my 10 requested rows all passed; the three failures are contract checks,
and each was run against the base commit (`/tmp/wt-adoption-base`, a `git worktree` of `bd37681f`) to
find out whether it is mine:

| check | on this branch | on base `bd37681f` | verdict |
| --- | --- | --- | --- |
| `deploy-wait` (`scripts/test-deploy-wait.sh`) | 1 failure: `selfwake/withdraw`, then `selfwake/install` on the next run | 1 failure: `served/install` | **pre-existing and load-sensitive**: the failing line MOVES between runs of the same tree, and the diff touches no deploy code |
| `esc-stops-pty` (`scripts/test-esc-stops-pty.mjs`) | 17 ok, 1 failed: "`bash: Esc brings the prompt back at once (300 ms idle...)`" | the same 1 failure, same line | **pre-existing**: a timing row under load (this node ran several missions' suites) |
| `install-guards` (`scripts/test-install-guards.sh`) | 6 failed, all of the shape "`upgrade: refused inside a turn running on the node it would replace`" | the same 6 failures, same lines | **pre-existing**; partly the environment this run was started in (`WASM_AGENT_IN_TURN=1` inherited from my own operation), and it reproduces with that variable unset on both trees |

So: every Lua row of the narrowed run is green on this branch, and no contract check fails here that does
not fail on the base commit with the same commands.

## 9. Proposed FACTORY.md / HANDOVER.md text (proposed, NOT written)

For FACTORY.md, under the rules about a mission's evidence:

> A field is carried with its rule. When a call is forwarded to a different handler on some route (the
> peer path, the adopted path, the code-mode pending path), the rule for each field - type, bound,
> refusal name - is asked from ONE function by every handler, and a row compares the routes by the
> effect they produce, not by whether the field name arrived. A parity row that only checks that a field
> was forwarded proves nothing about the call.

For HANDOVER.md:

> `bash` and `operation start` share `stdin` and `timeout_seconds`; adoption (`budget_ms`) hands a
> peer's bash call to `operation start`, so both handlers ask `tools.lua`'s `field_refusal` and
> `adopt_bash` asks it before clamping `timeout_seconds` to this node's 900 s ceiling.
> `scripts/test-bash-field-parity.lua` is the row that keeps the three routes saying the same thing.
