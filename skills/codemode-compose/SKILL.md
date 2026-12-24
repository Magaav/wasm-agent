---
name: codemode-compose
description: Compose JS, Python python3, Node, shell and Bash. Chain commands in a mixed language stream; tools.program, tools.pipeline, JSON stdin, large output, failed stage, stderr, recorded stdout, peer execution, independent probes and pending operations.
---

# Choose the output first

**In `run`, with local Bash:** plain command or raw text → `tools.bash`. One small JSON result → `tools.program(stage, options)`. Connected programs → `tools.pipeline(stages, options)`; 1–6 stages share one supervised Bash operation. No extra grant or peer transport. `programResult` decodes that operation's receipt; it does not start anything. For peer work use the explicit authorized peer path, not these local helpers.

A stage is `[runtime, source, ...stringArgs]`, **not argv**. Use `['bash','cat']`, not `['bash','-c','cat']`; Python is `python3`, Node is `node`. For an existing file use `{argv:['python3','report.py']}`. Single-program object form takes options in the object. Put data in `input` (strings are raw text, objects become JSON). Never interpolate data into source. Source and arguments are visible in command records. The `raw` argument can carry source verbatim: with `raw` containing key `py`, use `['python3',raw.py]`. Raw source is not stdin data.

## One Python program, object on stdin

```js
const input = {label:"O'Reilly $HOME 🍇", nums:[3,4]};
const h = await tools.program(['python3', `import json,sys
x=json.load(sys.stdin)
print(json.dumps([x['label'],sum(n*n for n in x['nums'])]))`], {input});
const r = h.state === 'pending'
  ? await tools.programResult(await wait(h.op,{nothrow:true})) : h;
if (!r.ok || r.value?.[0] !== input.label || r.value?.[1] !== 25)
  throw Error(JSON.stringify([r.op,r.error,r.codes]));
return r.value;
```

Expected `["O'Reilly $HOME 🍇",25]`. Check `ok` first, even if a legitimate value might be `false` or `null`.

## Failed middle stage: the last exit is insufficient

```js
const h = await tools.pipeline([
  ['bash','echo 42'], ['bash','cat; echo warn >&2; exit 7'], ['bash','cat']
], {wait_s:0});
const r = h.state === 'pending'
  ? await tools.programResult(await wait(h.op,{nothrow:true})) : h;
return {op:r.op,ok:r.ok,error:r.error,codes:r.codes,stderr:r.stderr,hasValue:'value' in r};
```

Observed shape: `{op:"…",ok:false,error:"stage",codes:[0,7,0],stderr:"warn\n",hasValue:false}`. No value is safe. Codes are ordered when available; stderr is combined. An incomplete receipt may omit codes. A raw wait sees the trailer; only pass the matching receipt to `programResult`.

## Pipe between runtimes, not through chat

```js
const h = await tools.pipeline([
  ['python3', 'for n in range(1, 101): print(n)'],
  ['node', `require('readline').createInterface({input:process.stdin})
    .on('line', s => console.log(Number(s) ** 2))`],
  ['python3', 'import sys; print(sum(map(int, sys.stdin)))']
], {wait_s:0});
const r = h.state === 'pending'
  ? await tools.programResult(await wait(h.op,{nothrow:true})) : h;
if (!r.ok || r.value !== 338350) throw Error(JSON.stringify([r.op,r.error,r.codes]));
return r.value;
```

## Final JSON and overflow

Final stdout: one JSON value, **24 KiB** (24576 UTF-8 bytes including whitespace) by default. Intermediate pipes can carry more. For a known larger result set `maxBytes` (1–262144, **256 KiB** maximum). The helper verifies and reassembles recorded pages in JS only when needed. Return a summary to the model:

```js
const h = await tools.program(['python3', 'import json; print(json.dumps(list(range(10000))))'], {maxBytes: 65536});
const r = h.state === 'pending' ? await tools.programResult(await wait(h.op,{nothrow:true})) : h;
if (r.error === 'limit') return {op:r.op, preview:r.stdout, bytes:r.stdout_bytes, next_offset:r.next_offset};
if (!r.ok || !Array.isArray(r.value)) throw Error(JSON.stringify([r.op,r.error]));
return {count:r.value.length, last:r.value.at(-1)};
```

On overflow, `ok:false, error:'limit'` has no `value`. `stdout` is only a text preview (up to 4 KiB, capped at `maxBytes`); `has_more` is true. For another page use `await read(r.op,{offset:r.next_offset,limit:24576})`. Never parse the preview as the whole result or rerun the command. Always `await tools.programResult` on resume: larger results may need asynchronous reads.

`wait_s:0` can return either a pending or a finished receipt. Do not relaunch a pending or uncertain operation. Preserve its ID if admission or settlement fails.

## Recover the supervisor's recorded stdout

```js
const h = await tools.bash({command:`python3 -c 'print("A"*40000+"END-7531",end="")'`,nothrow:true});
const op = h.op ?? h.operation_id;
if (!op) throw Error('missing operation');
const r = h.state === 'pending' ? await wait(op,{nothrow:true}) : h;
if (r.code !== 0 || !r.output_complete) throw Error(op);
let offset=0, pages=0;
const expected='A'.repeat(40000)+'END-7531'; // small, known ASCII fixture only
while (offset < expected.length) {
  const p = await read(op,{offset,limit:24576});
  if (p.offset !== offset || p.text_lossy || p.available_bytes !== expected.length ||
      p.next_offset <= offset || p.next_offset > expected.length ||
      p.content !== expected.slice(offset,p.next_offset)) throw Error(op);
  offset=p.next_offset; pages++;
}
return {op,bytes:offset,pages,verified:true};
```

Observed 40,008 bytes, two pages, verified. `read(op,{offset,limit,stream})` or `tools.read_op` returns `{op,operation_id,stream,offset,next_offset,available_bytes,content,text_lossy}`. `stream` is stdout (default) or stderr, limit at most 24576 bytes. Here the expected fixture is ASCII so byte offsets and string slice indices coincide. For general output check contiguous offsets, actual `available_bytes`, `next_offset` progress, and `text_lossy`. On lossy pages, use `content_base64` as bytes or stop. Do not use JS string length for byte cursors. For large producers you control, prefer an in-pipe reducer and validate its small result. Never rerun a producer just to inspect its output.

**Different problem:** presenting a native read/edit receipt or a cached batch? See `codemode-output` for `showCall`, `tool_result` and continuation cursors. They are not the command's stdout paging interface.

## One local chain, one operation

Use `tools.program(['python3', raw.source], {input})` for inline code or
`tools.program({argv:['python3','report.py'],input})` for an existing script with imports. Keep untrusted data in stdin, not source or command text.

```js
const h = await tools.pipeline([
  ['python3', raw.emit], ['node', raw.transform], {argv:['python3','summarize.py']}
], {input: request, wait_s: 0});
if (h.state === 'pending') return {op: h.op};
if (!h.ok) throw Error(JSON.stringify([h.op, h.error, h.codes]));
return h.value;
```

Collect a pending job with `await tools.programResult(await wait(op,{nothrow:true}))`.
Check `ok` and the task-specific result. Intermediate stdout is a pipe. Source and arguments are visible in
the Bash command. Do not replay an effectful producer on failure: save a small
verified checkpoint in `vars` and retry only the safe downstream part.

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
