---
name: codemode-compose
description: Compose JS, Bash, Python, Node and existing scripts in one run. Use for pipelines, JSON stdin, large output, peer execution, independent probes and pending operations.
---

# One run per decision

Keep predictable work together. Stop on a new choice, changed identity, missing
permission or uncertain effect. One run is **not** a transaction: earlier calls
may have finished even if the script throws. Inspect `done` and existing handles;
never replay a write to recover its output.

## Small result: reduce in JS

Use `tools` locally or `tools.at(id)` for the verified peer. Check the actual
runtime and directory there: a phone's Android shell is not Termux. Pass data as
stdin, not interpolated shell text. For source alone, use `command:'python3 -',
stdin:raw.source`; if the program also reads stdin, use an existing script instead.

```js
const r = await tools.bash({command: 'python3 report.py', stdin: JSON.stringify(request)});
if (r.state === 'pending') return {op: r.op};
if (r.code !== 0 || !r.output_complete || r.stdout_truncated) throw Error('check report output');
const rows = JSON.parse(r.stdout);
if (!Array.isArray(rows) || rows.length !== request.count) throw Error('unexpected row count');
return rows.length;
```

## Large result: reduce where the data lives

For trusted programs on the same target, pipe to a verifier. Require both a
successful pipeline and a task-specific check. Use a private file and manifest
instead for restart, binary data or multiple consumers. For files between nodes,
use the peer's `fetch` or `put` with approved paths and check the receipt.

```js
const r = await tools.bash({command: 'set -o pipefail; python3 emit.py | node verify.js',
                            stdin: JSON.stringify(request)});
if (r.state === 'pending') return {op: r.op};
if (r.code !== 0 || !r.output_complete || r.stdout_truncated) throw Error('check verifier output');
const result = JSON.parse(r.stdout);
if (result.count !== request.count || result.sum !== request.sum) throw Error('inventory mismatch');
return result;
```

A completed command can still have a truncated preview. To inspect original
bytes use `read(op, {offset})` and advance by `next_offset`, not string length.
Do not join lossy text pages. A pending result needs `wait(op)` and the same
exit, completeness and value checks before use.

## Independent probes: start, then collect

`Promise.all` alone does not guarantee concurrent execution. For a small fixed
pair of independent, authorized observations, keep each start and result visible.
Do not parallelize dependent actions or conflicting effects.

```js
if (commands.length !== 2) throw Error('expected two probes');
const starts = await Promise.allSettled(commands.map(command => tools.bash({command, wait_s: 0})));
return await Promise.all(starts.map(async s => {
  if (s.status === 'rejected') return {error: String(s.reason)};
  const h = s.value;
  try { return h.state === 'pending' ? await wait(h.op) : h; }
  catch (e) { return {op: h.op, error: String(e)}; }
}));
```

Check every required entry, not just the returned array. If a handle is still
pending, keep it; `pending()` lists open work. A lost reply is not evidence that
nothing ran. Reconcile uncertain effects before attempting anything else.
