# refusals-that-help: an edit, guard or search refusal costs one round, not three

Branch `change/refusals-that-help` off `0d8657e5`. Everything below was measured on this node in this
worktree, through real code-mode run blocks or the runner's own output; each claim names the commit that
implements it. Nothing was pushed, nothing was released, no live peer was touched.

## 1. What changed, item by item

| group | commit | measured before | now |
|---|---|---|---|
| (a) edit anchor fence | `a633ee58` | the refusal's tool result carried `anchor_line`, its model-read `message`/`fix` did not; the fix said "read the page that holds the anchor (read with offset/column, or the truncation.next...)" | `message` names the line and the page the session was served, `fix` names the read call in the fields `read` actually takes (`offset`, `limit`), and the result carries `next.read = {path, offset, limit}` and `served` |
| (d) search + (b) globals | `f18172c2` | `tools.wait(...)` → "tools.wait is not a tool here. searchTools(\"wait\") finds tools by words", then `searchTools("wait")` answered the `codemode` schema and never said `wait` is a global | `SANDBOX_GLOBALS` is the one table of the sandbox's globals (name, spread, exact call form, one line of what it does); a query that names one is answered FIRST as `{found:false, global:true, form, reason}`; a plain miss now carries `suggestions` |
| (e) the factory's own rows | `475b0422` | `discriminates\tscripts/test-site.py\tAssertionError: the knob is still old` - no line, and the log was deleted with the scratch tree | the row names `(line N of the test)` read from the runner's own output, every row log lives in one named place (`$WORKROOT/logs`), each BLOCKING row prints its own log, and the header names the binary the Lua rows ran |
| (c) secret guard | `ee91bd57` | `git commit -m "... memory.db ..."` was refused, effect none, and so was a heredoc that merely wrote the sentence into a file | the VALUE of `-m`/`--message`/`--body`/`--comment`/`--note`/`--description` is matched away when it is a plain literal; a message carrying `$(...)` or a backtick is refused in full; every other shape unchanged; the store note now names `wa events` |
| (i) write-back of a cut read | `20dbedde` | **NOT HELD - P1**: a 306 000-byte file read as its first 24 576 bytes could be written back with `content: r.content`, answered `ok:true`, and left 24 576 bytes (281 424 lost) | `write_of_partial_read_page`: the exact case (existing file, served at this version, a served range that is a PART of it, body is exactly those bytes) is refused with effect none; a new body, a whole-file read, an edit, or no page record all pass as before |
| stray root files | `35e1b5dc` | `r2.py` and `u1.py` (commit 7e5ff9b1) sat at the tree root; nothing checked | both removed; `scripts/test-no-stray-root-files.lua` fails on any top-level `*.py` not in its allow-list |
| (d) sandbox timers | see "still open" | `typeof setTimeout === "undefined"` (the ledger tally in codemode.lua: setTimeout 40, Buffer 17, HOME 16, location 12, require 6) | `setTimeout`/`clearTimeout` installed in the guest by `rust/wa-capabilities/src/quickjs.rs` (`TIMER_SHIM`); `setInterval`/`setImmediate` refused with a text that says what to write instead |

## 2. Brief premises that were already false, measured

* **(a) "the refusal does not say which line the anchor is on"** - half true. `39a28c88` (20/11) put
  `anchor_line`, `anchor_last_line` and `pages` in the refusal's own tool result. What the model reads -
  `message` and `fix` - carried neither, so the line was one evidence fetch away. The fix therefore kept
  the guard and moved the facts into the text the model reads (and spelled the read call correctly, which
  the first draft did not: it said `line`, and `read` takes `offset` for the line - the new row caught it).
* **(b) `edit` old_string/new_string learned only after the call** - fixed. `edit` accepts
  `old_string`/`new_string` as aliases today, and `oldText` is refused with both accepted forms spelled out
  (`unsupported_edit_option`, measured). What is still weak is `operation` (see 5).
* **(d) `searchTools("github")` empty with `gh` installed** - fixed 22/11: a miss carries a `reason` and
  the installed program. The live gap was a search for a name that is a sandbox GLOBAL, not a tool.
* **`wait`/`cancel`/`pending` are globals** - confirmed in the sandbox by `typeof` through a run block, and
  now pinned by row `scripts/test-tool-search-globals.lua` rather than by a comment.

## 3. P1: (i) did not hold, and was fixed here

The brief said "if the write-back is NOT refused today, that is a P1 finding: say so at once". It was not.
Reproduced on `0d8657e5` with a real run block:

```
read  305 999-byte file  -> truncated:true, bytes_read:24576, file_size:306000
write {path, content: r.content} -> {"ok": true}
file afterwards: 24 576 bytes
```

The read said it had cut the file; the write said nothing. `20dbedde` refuses exactly that body with
`write_of_partial_read_page`; `scripts/test-read-truncation.lua` section (f) fails on `0d8657e5` at
"writing the page back is refused by name: {\"ok\":true}" and passes here (75 checks).

## 4. Texts to approve (model- or operator-facing, verbatim)

1. `edit_anchor_outside_read_page` message:
   "the anchor sits on line 220 of this file, and this session read only part of this file: at this version
   it was shown lines 1-10, so the bytes it quotes came from a page nobody was given (lua/core/file_tools.lua)."
2. its fix:
   "nothing was written: `read` with `offset` 220 (the line) and `limit` 12 shows the bytes at the anchor,
   then send the same edit; a whole-file read clears this too."
3. its tool-result note: "this session read only part of this file: some of the bytes the anchor covers were
   never returned by a read. Read from line 220 (read takes offset for the line and limit for the count) and
   quote the bytes from that page, or read the whole file; a whole-file read of the same version clears this."
4. `searchTools` answer for a global (a member of the array, not a throw):
   "'wait' is not a tool: it is a global of this sandbox, called exactly as wait(op | [ops], {wait_s, until}),
   without `tools.` in front - it resumes a call that answered {state:\"pending\", op} and returns its result."
5. the `setInterval` fix: "There is no setInterval in this sandbox: a repeat is written out - for (let i = 0;
   i < n; i++) { await sleep(ms); ... } - because an interval nobody clears would keep the script running.
   setTimeout(fn, ms) does exist, and pauses with the host's sleep."
6. the `setImmediate` fix: "There is no setImmediate in this sandbox: setTimeout(fn, 0) defers to the next
   yield of the script, and await sleep(ms) - 0 to 5000 ms, in the host, so it spends none of the script's
   budget - is a real pause."
7. `write_of_partial_read_page` message: "the body is exactly the 24576 bytes this session was shown of a
   306000-byte file (lines 1-482), so this write would replace the file with a window onto it
   (lua/core/file_tools.lua)."
8. its fix: "nothing was written. Read the whole file first, or change the part you mean with `edit`
   (`old_text`/`new_text`); a `write` needs the complete body."
9. the secret guard's store note: "this is the node's own store: it holds the MCP registry, every
   connector's approval and the session ledger, so an agent tool neither reads nor writes it (wa show /
   wa vault are the surfaces; the ledger itself is read with wa events)"
10. `test-discriminates` row shape (operator-facing): an `asserted` row's reason now ends
    "(line 2 of the test)", and each blocking row is followed by "log for <test> (<path>):" and the first
    three lines of that log. The notes' item (c) request, "every hint names a call that EXISTS", applies to
    #2: `read` takes `offset`/`limit`, and the row asserts it.

Cache cost: every text above is refusal or tool-result text, sent only when its refusal fires or its
answer is asked for. Nothing was added to an always-on prompt. The 18:55Z/CODEMODE globals table and the
timer shim live in the guest, not in a prompt: **zero prompt bytes**.

## 5. Proposals (not written by this branch)

**(f) "reply with exactly: ok" cannot be obeyed.** Every answer ends with a `<turn>` block, so an exact
reply is impossible to give. Proposed instruction text for `AGENTS.orchestrator.md` / the harness prompt:

> The feedback block is always appended by the harness and is not part of your answer: when a request says
> "reply with exactly X", send X as the whole answer - the block is added after it and is not a reply.

Cache cost: one sentence in the system prompt, paid every turn. The alternative (suppressing the block on
request) changes the journal's shape and is the operator's call, not a worker's.

**(g) a failing row stops at its first assertion.** `scripts/lib/land-row.lua` runs each `check` with
`assert`, so a row reports the FIRST failed assertion; the report of a failed check also names the CALL
SITE, not the helper's own assert line (note 99). Proposed change to the row helper: collect failed
assertions in the helper instead of `assert`ing on the first, print each with its own label, and throw once
at the end with the count - so "fails on the old code" names every assertion the test was written for.
Not done here: it is the land row's contract and it belongs with the landing machine.

**(h) the done gate refuses a worker correcting its own wrong probes**
(`done_check_removal_requires_operator_words`, note 7). Proposed path: a probe removal may be proposed with
`reason` naming the probe and why it was wrong, and the gate records it as `replaced_by_worker:<sha>` for
the operator to review, instead of requiring the operator's words. **Not measured here**: the note count
over the ledger was not taken (the ledger database is refused to the agent's own tools, which is item (c)),
so this stays a proposal until somebody counts it.

**18:55Z (a) hints that name a call which does not exist.** Two rust texts still fall under the rule, and
they are outside what I could test without a build+review cycle of their own:

* `owner_gone_note` - "...readable by id (operation read)..." should read
  `tools.operation({action:"read", id})`;
* `moved_to_background_note` - "...operation {id}, await it." should read `wait("op-...")` (the sandbox
  global `wait`, which this branch proves exists and now explains).

Both are in `rust/wa-capabilities/src/operations.rs` (landed in `59a14416`). A walking test over every
hint string in `lua/core` and the components belongs with them; the shape this branch leaves in place is
`scripts/test-tool-search-globals.lua`, which asks the sandbox `typeof` for each name it pins.

**(b) `operation` still names one unrelated field.** Measured on this node: `tools.operation({action:"start",
label:...})` answered "operation unknown field: label - start reads none of these... The deadline is
`timeout_seconds` (1-86400)". It names one accepted field and not the action's set, which is the shape
`edit` already answers better ("it takes `path` ..., `edits`, `range_edits`, ..."). The fix belongs in
`rust/wa-capabilities/src/operations.rs` and wants Fable's review of the new sentence.

**FACTORY.md / HANDOVER.md** (proposed text, not written):

> **A refusal is measured, not assumed.** When a note says a refusal cost a round, reproduce it against the
> branch's base through the path real use takes (a run block, the runner's own output) before changing
> anything: `39a28c88` had already put `anchor_line` in the fence's result, and the round was being spent on
> the two sentences the model reads. The fix is the text or the field the model lacks, and the test must
> fail on the base - not on the old code's absence of the sentence you are about to write.

## 6. What I did not do, and could not verify

* **No full suite, and the narrowed one never started.** Per the G-wave rule the run was launched as
  `flock -o ~/Work/missions/.suite.lock env WA_FAST_ROWS=/tmp/rows-refusals.txt bash scripts/fast.sh`; it
  sat on that lock for about 40 minutes with three other missions holding it and no process of its own, so
  it was cancelled and every row was run singly against this tree's freshly built binary instead (which
  the brief allows: "plus your own new tests run singly"). What ran, all green: test-codemode-globals (33),
  test-tool-search-globals (36), test-codemode-pending (108), -parity (56), -errors (10), -friction (21),
  -presentation (46), -wait-shape (25), test-read-truncation (75), test-edit-anchor-refusal (23),
  test-secret-guard (45), test-remote-edit (46), test-refusal-contract (17 737), test-tool-schema-fidelity
  (69), test-no-stray-root-files, test-land-quick (81), test-land-gate-rows (82), test-land-gate-log (8),
  and node scripts/test-discriminates-test.mjs (42). `test-fast-row-environment.lua` skips itself outside
  `scripts/fast.sh`, by design. `scripts/test-host-return-docs.lua` was not owed: no `docs/HOST.md` and no
  capability description changed - the model-read strings are refusal texts, listed for Fable above.
* **The build is this tree's own.** `cargo build --release --offline -p wa-host` with
  `WA_CODEMODE_BUILD_ASSETS` pointing at the prepared, hash-verified assets, into this mission's
  `CARGO_TARGET_DIR`; the rows above ran against that binary.
* **Pre-existing failure, named**: `scripts/test-codemode-native.lua` fails on `0d8657e5` exactly as here
  ("opt-in adds one tool, direct tools retained"), so it is not this branch's.
* **The worktree is shared with another live session**: `rust/wa-queue/src/tests.rs` was modified in this
  tree at 22:29 (52 added lines, a whatsapp read-contract test) by something that is not this mission. It
  was never staged and never touched by this branch; every commit here names its paths explicitly.
* **`setInterval` is not shimmed** and that is a decision, not an omission: an interval nobody clears keeps
  the sandbox until the CPU guard, and the sleep budget makes a later link fail mid-chain as an unhandled
  rejection. A loop with `await sleep(ms)` says what it does, and the refusal says so.
* **`fetch`, `Buffer`, `require`, `process`, `structuredClone`, `TextEncoder`, `URL` are still absent**, on
  purpose: each would have to promise a filesystem, a process or a network the sandbox does not have, and a
  shim that lies is worse than a ReferenceError that names the route (`tools.bash`, `tools.remote`, the
  `raw` argument). `console`, `Promise`, `btoa`/`atob` are present and unchanged.
