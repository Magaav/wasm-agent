# slim-settled-handle

Priority 2 (Fable 23/11). A command that settles through `wait(op)` answered the whole operation
record - 46 fields, 1,624 bytes for 5 bytes of stdout - while the same command called directly answers
12 fields, 261 bytes, and `docs/CODEMODE.md` has promised "the same shape a direct call answers" since
21/11. Branch `change/slim-settled-handle`, base `ffd2a0a5`, worktree
`/home/victor/Work/missions/slim-settled-handle/wt`.

Two commits carry every claim below:

* `01b3b519` - the settled answer goes through the one allow-list, the pending handle is untouched, the
  record keeps every field, a local answer names its node, and the new row.
* `61a963ed` - the family that says WHY a call never ran (`queue_state`, `queue_waited_ms`,
  `blocked_on`, `blocked_note`, `settled`), the doc, and the row's section 9 that pins it.

## 1. Re-measured on the base, one real run block

One probe under the node (`WA_SCRIPT`, its own scratch home), through
`tools.dispatch(memory, 'codemode', {code})` - the door the model's `run` tool reaches - with
`echo hi` called directly, and `sleep 3; echo done` first as a handle (`wait_s:0`) then settled by
`await wait(h.op, {wait_s:60})`:

| case | base `ffd2a0a5` | this branch |
| --- | --- | --- |
| direct `bash` (`echo hi`) | 12 fields / 261 B | 13 / 273 B (the node) |
| the same command inside a run block | 15 / 425 B | 16 / 437 B (the node) |
| a handle right after `wait_s:0` | 13 / 710 B | 13 / 710 B - **untouched** |
| **settled by `wait(op)`** | **46 / 1,624 B** | **20 / 520 B** |
| `operation {action:"status"}` | 26 / 1,033 B | 26 / 1,033 B - **not slimmed** |

The 27 fields the base leaked into a script's settled answer were `cleanup, cleanup_budget_ms,
containment, cpu_priority, cwd, cwd_requested, cwd_source, effective_cwd, elapsed_ms,
last_output_elapsed_ms, output_bytes, output_omitted, output_streams_closed, overdue, owner,
owner_boot, owner_process_id, process_exit_code, process_exit_elapsed_ms, promoted, session, settled,
status, stderr_path, stdout_omitted, stdout_path, timing` - the row names them, measured, when it runs
against the base.

### Premises in the brief that were wrong, measured

1. "about 38 fields" for the settled record: it is **46** on this base.
2. "A direct `tools.bash` answer is 12 fields / 261 B": true for the **direct dispatcher** answer, and
   that is the number the node cost is measured against. The answer a SCRIPT gets for the same inline
   command is 15 / 425 B - it carries `stdout_bytes`, `stderr_bytes` and the output hint as well - so
   "direct" and "inside a script" were already two answers by three fields before this mission. The
   settled entry now matches the script's own answer, which is the pair a script actually compares.
3. "showCall shows the same short result shape for both": **not achievable as written, and measured**:
   `wait` is not an admitted call (only tools are, `lua/core/codemode_view.lua:17`), so showCall can
   never show a settled `wait` entry - it shows the CALL, whose evidence is the answer. Through a real
   run block the row shows both doors carrying the allow-listed shape (no `timing`, no
   `effective_cwd`), and `scripts/test-slim-settled-handle.lua` says so in place of the story the
   brief assumed.

## 2. The change

`lua/core/bash_result.lua` (`slim_for`) is the one function. Three callers now reach it, and the
module's header names all three:

* the dispatcher wraps every call (`lua/core/tools.lua`, unchanged);
* a script's own call (`lua/core/codemode.lua`, unchanged);
* a call **resumed from a handle** - `lua/core/codemode_pending.lua`, `script_result`, added by
  `01b3b519`, used by `M.wait` (the `wait(op)` entry), `M.announce` (the `pending_settled` row) and
  `M.wake_settled` (the wake row).

A handle that is still PENDING never reaches that helper (it is built by the local `handle`
function), and the helper returns anything that is not a settled answer unchanged. The retained blob
(`results.get(op)`) and the operation record keep every field: the slim happens at the boundary where
an answer is handed to the model, not in `settle()`, which is what stores the record.

The command text rides with the handle (`record.command`, set by the two executors that start a
command) for the ONE field built from it - the `rg -rn` is `--replace` note - so a resumed call answers
what a direct one answers. It is never copied into an answer, and the pending index is the only place
it is written (16 handles per session at most).

`61a963ed` closes a gap the mission's own narrowed run found in the FIRST fast run, not by reading: a
settled queue timeout arrived without `queue_state`, `queue_waited_ms` and `settled` -
`scripts/test-codemode-queue-timeout.lua` failed 3 of 3 on this branch and passed 3 of 3 on the base
worktree. Both producers dropped them (a direct call lost them before this mission too), so the
allow-list gained the family that says WHY: `queue_state`, `queue_waited_ms`, `blocked_on`,
`blocked_note`, `settled`. All are absent in the normal case, so they cost zero bytes until a caller
needs them.

## 3. Item 3: should a local answer name its node - measured, and done

**The number.** `,"node":"wt"` is **12 bytes** in this checkout and 15 on a node named `avell`:
+4.6% / +5.7% of the 261-byte direct answer, +1.0% of the old settled answer. Across the 200 recorded
results `write-names-its-node` measured, `node` cost 3 bytes per call of which 37 of 200 carried one -
16 bytes per carrying call; a local command's answer is a carrying call now.

**The cost of deciding the other way.** An answer with no `node` answers "which machine ran this" with
an ABSENT key. `write-names-its-node` was created because a model paid a whole round for exactly that
inference on `tools.write`; a command's answer is the same question about the same machine, and the
settled entry is where it hurts most, because a handle resumed" next turn is an answer whose call the
model no longer remembers writing.

**Decided: yes, done in `01b3b519`** - for the answer to a LOCAL `bash` call, in `slim_for`, so every
producer (direct, script-inline, `wait(op)`, announced, wake) names the same machine in the same field.
A peer's answer keeps its own node and is never relabelled, and a shape that is not a command envelope
(a refusal, a pending handle, a read page) keeps exactly the fields it had. The machinery measured at
**1.7 us per call and 4.96 ms once per process** (the one-time name read; 20,000 calls timed in a
scratch node), so the field is not a latency.

## 4. Tests

`scripts/test-slim-settled-handle.lua` - **new row, 92 checks**, nine sections, all through one real
run block: the direct answer, the script-inline answer, a PENDING handle untouched (13 fields,
`stdout_path`/`log_path`/`progress`/`next` kept), the settled entry inside the allow-list (and the 13
record fields absent), the node on all three answers, the operation record still whole (26 fields,
`timing.total_ms` present), the announced `pending_settled` row in the same shape with `result_sha256`,
the `rg --replace` note surviving the handle, showCall's view, and section 9 pinning the WHY family.

It refuses the real `~/.wasm-agent` (`scripts/lib/scratch-home.lua`), names its own scratch home and
uses local commands only: no peer, no fleet, no model, no network.

**It fails on the base**, in a separate worktree (`git worktree add --detach /tmp/slim-base ffd2a0a5`,
no stash), at the mission's own assertion:

    lua error: ...:34: the settled entry carries nothing outside the allow-list: cleanup,cleanup_budget_ms,
    containment,cpu_priority,cwd,cwd_requested,cwd_source,effective_cwd,elapsed_ms,last_output_elapsed_ms,
    output_bytes,output_omitted,output_streams_closed,overdue,owner,owner_boot,owner_process_id,
    process_exit_code,process_exit_elapsed_ms,promoted,session,settled,status,stderr_path,stdout_omitted,
    stdout_path,timing

**Wired** by the existing inventory, not a list: `scripts/lib/fast-rows.sh:103`
(`wa_fast_row_candidates`) globs `scripts/test-*.lua`, and `scripts/test-core-parity.sh:45` uses the
same function, so the fast path and the full gate's Lua section both reach it with no edit.

### Runs on this node (avell)

* Narrowed fast path (`flock -o ~/Work/missions/.suite.lock env WA_FAST_ROWS=/tmp/slim-rows.txt bash
  scripts/fast.sh`), 52 of 364 Lua rows - my 23 plus the never-dropped core rows - at `61a963ed`,
  binary built from this tree (`fast: 51/52 passed`):
  * `scripts/test-write-node-receipt.lua` FAILED, and **fails identically on the base worktree** (same
    line 33, same `graph_index` miss): pre-existing in this scratch environment, not this branch.
  * the first narrowed run on `01b3b519` failed `scripts/test-codemode-queue-timeout.lua` - that one WAS
    mine, and `61a963ed` is its fix; it is green now (20 checks), and green in the third run.
  * `deploy-wait` (shell row) failed once at load 9-10 and passes alone (`deploy wait ok`); `esc-stops-pty`
    failed in both fast runs and passes alone twice with this tree's binary (`18 ok, 0 failed`):
    measured `839 ms` against a limit of `806 ms at load 6.72`, a row whose own header records
    main-health measuring it red at ~10 load on 23/11. This change's cost on that path is the 1.7 us /
    4.96 ms measured above.
* `scripts/test-slim-settled-handle.lua` alone: green (92 checks); the same file on the base worktree:
  red at the assertion quoted above.
* `scripts/sync-prompt-docs.lua` (check): `ok (4 blocks current)`; `scripts/test-prompt-golden.lua`:
  `ok (20 checks)`; `scripts/test-prompt-tool-names.lua`: `ok (286 checks, 0 skipped)`.
* `bash_result` is touched, so its own row: `scripts/test-slim-bash-result.lua` green (153 checks,
  `slim_bytes` 288 with the node). `bash_result.slim` itself is unchanged - the node is added in
  `slim_for`, decided by the call - so that row's recorded base answers still judge the same list.

## 5. What a reader should not assume

* The `node` field is **absent** when the node's own name cannot be read (a receipt never invents a
  node), and it is **absent** on a refusal: a refusal is not a command envelope, and the module's
  "unknown is not yes" rule wins over symmetry there. Say the word and refusals can carry it too.
* `esc-stops-pty` and `deploy-wait` are load-sensitive rows on this machine today (numbers above). I did
  not make them green; I measured them alone.
* The wake row's shape is the same allow-list now, so a wake for a `bash` handle carries 20 fields
  instead of 46. Its own row (`scripts/test-handle-wake.lua`, `scripts/test-handle-wake-turn.lua`) is
  green; no test asserted a record field on a wake row, so nothing was loosened.
* One runner fact cost three runs and belongs in the record: `WA_FAST_ROWS` names a **FILE**
  (`wa_fast_row_filter <candidates> <request-file>`), not a list - a space-separated list is refused by
  name with exit 2. `scripts/lib/fast-rows.sh` is fine; only the brief's example reads as a list.

## Texts to approve

New model-facing field names, verbatim (no sentence, cue, schema or description changed anywhere -
`git diff ffd2a0a5..HEAD` touches `lua/core/bash_result.lua`, `lua/core/codemode_pending.lua`,
`docs/CODEMODE.md` and the new row, and no `description =` line is in it):

1. `node` - on the answer to a LOCAL command, carrying this node's name as `nodes` reports it, e.g.
   `{"code":0,"node":"wt","ok":true,"operation_id":"op-...","stdout":"hi\n",...}`. Absent when the
   name cannot be read.
2. `queue_state`, `queue_waited_ms`, `blocked_on`, `blocked_note`, `settled` - kept on a command's
   answer instead of dropped: the fields that say it never started, and that it settled rather than
   became unknown.

Nothing here was released, deployed, installed or run against a live peer: the work is two local
commits on `change/slim-settled-handle`, and FACTORY rule 12 was never in play (no install into
`~/.local/bin`, no edit of `installed.txt`).
