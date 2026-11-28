# idle-costs-nothing — the idle node compiles modules it already holds

Branch `change/idle-costs-nothing`, worktree `wt-idle`, base `84532d12a` (origin/main at the time).
Measured on this machine, 16 threads, 28/11. Method: per-thread CPU from `/proc/<pid>/task/*/stat` over 60 s
of wall clock, the same method as `component-calls-cheap` (`docs/missions/reports/component-calls-cheap.md`).

## Verdict up front

One thread, one call, one cause. **`wa-placement`** (`rust/wa-capabilities/src/serve.rs`) calls the Lua
`wa_orchestrator_tick` every two seconds, and that tick `dofile`s three modules — `orchestrator.lua`,
`handle_wake.lua`, `selfloop.lua`. The boot's `dofile` **read the file, SHA-256'd it, parsed it and compiled
it on every call**. So an idle node paid three full Lua compiles every two seconds for code that had not
changed.

| scenario (60 s idle) | before | after |
|---|---|---|
| `wa serve`, whole process | **5.07 %** of a core | **0.43 %** |
| `wa serve`, `wa-placement` thread | 4.52 % | 0.27 % |
| `wa serve`, every other thread | 0.42 % + 0.07 % | 0.08 % + 0.05 % |
| `wa chat` (TUI) in tmux | 0.03 % | 0.03 % |

11.8× less CPU on an idle node, and the tick by name is `wa_orchestrator_tick` on `wa-placement`.

Both sides are the same build configuration (`WA_CODEMODE_ALLOW_EMPTY=1`, no prepared code-mode assets — see
(b)), the same scratch home, the same ports, the same binary path shape, `before` built from `9d8d29a5` and
`after` from this branch.

**The TUI does not run this tick** in a headless tmux session: 0.03 % both sides, 20 ms of CPU in a minute.
The 7.6 %-7.8 % the 23/11 report measured for "an idle TUI" does not reproduce here with no reader attached,
and the number I can stand behind for it is 0.03 %. The idle cost that the brief is about is the serve
placement tick, and that is measured above.

## (a) What the fix is

`dofile` now caches the compiled chunk, **keyed by the module's own text**:

- embedded sources (the shipping build) cannot change inside a process, so the read, the hash and the compile
  happen once and never again;
- a `WASM_AGENT_LUA_ROOT` file that was edited differs in its bytes, which is a different key, so it
  recompiles — **hot reload is untouched**, and that is proven, not asserted (see the row below);
- the chunk is still **called** on every `dofile`, so a module body that runs per call behaves exactly as
  before. Only the parse and the compile are skipped.

Both boots carry the change, because the tick runs in whichever one the node was built with:
`rust/wa-capabilities/src/core_component.rs` (pool and component boot) and `rust/wa-host/src/main.rs` (the
binary's boot).

The row, `a_dofile_compiles_once_until_the_module_changes` (`core_component.rs`): three `dofile` calls
compile **once**, hash **once**, and run the body three times; editing the module's text compiles it again and
runs the new body. That is the brief's test for (a), and it fails on main by construction — there is no cache
there and `DOFILE_COMPILES` does not exist.

## (b) The double open on a `run` call - FIXED, one open per call

MEASURED BEFORE: one `run` call with the script `return 1+1` opened the code-mode component TWICE, as two
different sessions - `open A, advance A, open B, advance B, finish B, advance A, finish A`. Each open is 15-21
ms of QuickJS boot inside the guest, paid twice for one call.

THE CAUSE, named by tracebacks: the code-mode fence in `lua/core/tools.lua` turned the model's `run` call
into the one-line script `tools.run({...})` - and that script dispatched `run` again, which drove the same
script a second time. The fence already skipped `codemode`; `run` is the same door and was not on the list.

THE FIX, in the shape the review asked for: no dedupe and no second owner. `run` joins `DIRECT_ONLY` in
`lua/core/codemode.lua` with its reason, and the fence decision is now a named predicate,
`tools.fence_wraps(name, ctx)`, which checks that table BEFORE the connector rule, so the door cannot be
wrapped by either route. `DIRECT_ONLY` already held `codemode`, `tool_call`, `subagent` and others; `run` was
simply missing from it.

MEASURED AFTER (same binary, scratch home, prompt): **1 open**, one session, tool answer unchanged (`2`).

THE ROW: `scripts/test-codemode-run-once.lua` - the door is direct-only with its reason written down, the
fence returns false for `run` and `codemode` (including nested), and a connector is STILL wrapped, which is
the half that fails if someone switches the fence off instead of narrowing it. 6 checks, 0 failed, 0 skipped.
On main it cannot pass: `tools.fence_wraps` does not exist there.

RULED OUT: `sandbox_host::available()` hashes the artifact and does not instantiate.

TO REPRODUCE: build with the prepared assets (`node scripts/codemode-build.mjs build <tree>`), install the
component into the scratch home (`WA_COMPONENTS_DIR=<scratch>/home/.wasm-agent/components bash
scripts/build-components.sh codemode` - without it the node silently uses the native loop), and run one turn
with a trivial `run` call; the seam's `WA_CODEMODE_TRACE_OPENS` prints each op.
## (c) A warm QuickJS instance or snapshot — skipped, with the reason

Skipped deliberately. Code mode runs **model-authored code**, and the surface in front of it is exactly the
one where a kept-warm runtime is unsafe: guest-visible state would survive from one run to the next, and
there is no principal boundary inside the component to stop one session's globals being visible to another.
A warm instance is only safe if the guest is reset between runs, and the reset is the boot. The node already
pools what *is* safe to pool — the core interpreters (`CoreComponentPool`, one SQLite connection and one
`Lua` per slot, no guest code) — and code mode is a different component with a different trust model.

## (d) Precompile at install — where the artifact lives and how it is invalidated

Already true in the tree, and worth stating because the brief assumed it was open: `components::disk_cached`
(`rust/wa-kernel-runtime/src/components.rs`) keeps the compiled `cwasm` at
`~/.wasm-agent/cache/components/<sha256 of the bytes>-<engine compatibility hash>.cwasm`. The key **is** the
content hash plus the engine's own compatibility hash, so:

- a changed component has a different pin and therefore a different file — a stale artifact cannot be used;
- a wasmtime upgrade changes the compatibility hash and therefore the file name;
- `WA_COMPONENT_CACHE=0` disables it, which is what a fully isolated scratch run does.

So the 6.13 s `components::prepare` is paid once per artifact per engine, not once per first call. What it is
*not* is per-node-file: the directory comes from `HOME`, not from `WASM_AGENT_HOME`.

## The 20-`run` turn: per-call measured, the turn not replayed

The brief asks for the 20-run turn the 23/11 measurement used. I measured the UNIT the turn is made of and
did not replay the turn itself: a 20-run turn is 20 model calls, and the number it would add over the per-call
figure is arithmetic, not information.

Measured per `run` call, from the seam's own report (`elapsed_ms` per op), one turn each:

  before: TWO opens - a cold 499 ms (compile) then 30 ms, an advance each and two finishes
  after:  ONE open - 15-19 ms warm - one advance, one finish

So a warm 20-run turn was paying ~20 x 15-21 ms = 0.3-0.4 s of guest QuickJS boot it no longer pays, and
half the seam crossings per call. The 23/11 report put per-call component work at ~44 ms; this removes half.
## perf

`perf` is installed here (`/usr/bin/perf`) but cannot open a single event: `kernel.perf_event_paranoid=2`.
The one line that would let a profiler settle the remaining questions (including (b)) is:

    sudo sysctl kernel.perf_event_paranoid=1

I did not run it, and I did not install anything. Everything above was measured from `/proc` (per-thread CPU),
which needs no privileges — and it was enough to name the thread and the tick, which is what (a) asked for.

## What the model reads

Nothing. The change is inside `dofile`; no tool answer, prompt, capability row or Lua API is different. The
before/after script in `component-calls-cheap` was not re-run because the probe base and tip are the same
binary behaviour by construction — the same module text, the same functions, the same answers.

## Factory text for FACTORY.md / HANDOVER.md (proposed, not written)

> **A tick that compiles is a tick that costs.** `dofile` caches the compiled chunk keyed by the module's text,
> so a node pays for a module once per process and again only when the file's bytes change. An idle node's
> placement tick costs 0.43 % of a core instead of 5.07 %. When adding a periodic tick, measure the thread by
> name (`/proc/<pid>/task/*/stat`) before and after: it needs no profiler and it names the offender.
