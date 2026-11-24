# every-block-follows-the-width

Victor, 23/11: *"the create fence does not resize like all other components in the TUI once the TUI
gets more width. we had this problem with other components before... fix it in such a way that the next
added components naturally fit TUI resize."*

Branch `change/every-block-follows-the-width`, base `bd37681f`. Commits:

| commit | what it does |
| --- | --- |
| `3984c3d6` | the diff card is drawn at the width the frame has, not the width it was written at |
| `60ee5c95` | one registry of block kinds (`rust/wa-term/src/blocks.rs`), a status row the host clips at draw time |
| `f93d13bf` | the registry-driven pty row, and a markdown rule that is as wide as the frame |
| `8647cc14` | place, fold state and the cost of a resize, measured |
| (head) | a table's cells and natural widths travel; the host lays the box out at draw time |

---

## 1. Re-measured first: every block kind in a real pty, 80 -> 140 -> 60

Method: the real binary in a private tmux pty (the `scripts/lib/tmux-session.mjs` helper), `env -i`,
a scratch HOME that refuses to be the real `~/.wasm-agent`, a local SSE fixture playing the model. One
turn writes a file whose changed line is 130 cells long and answers with a table and a fence; a second
run calls `bash` with a 100-cell command and a `run` script with 110-cell rows, and is paged back so the
request, the thoughts and the tool rows are in view. Captures are in `captures/` (`before-card-*` is the
base, `after-card-*` the same screen after `3984c3d6`, `toolrows-*` the second run).

**The one Victor sees** — the Create card's changed row, base, at 140 columns:

```
 9|140|│  4 +     line = "value_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx                                                           |
10|140|       xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx_end"                                                              |
```

and after `3984c3d6`, the same width:

```
 9|140|│  4 +     line = "value_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx|
10|140|│↪xxxxxx_end"                                                                                                                              |
```

| block kind | widen 80 -> 140 | narrow 140 -> 60 | why, on the base |
| --- | --- | --- | --- |
| user prompt (`❯ …`) | follows | follows | prose, re-wrapped at draw time |
| pinned request row | follows (clipped to the frame) | follows | drawn per frame from the block's first line |
| answer text | follows | follows | `markdown.render` with `reflow`, host wraps |
| thinking block | follows | follows | same as an answer |
| commentary | follows | follows | same |
| tool rows (`⏺ Bash(…)`, its preview) | **NO** - stayed at 78 cells with an ellipsis | wrapped, with the ellipsis baked in | `clip(text, self.limit)` where the row was WRITTEN |
| run-block script row (band) | follows | follows (cut with `↪` in the gutter) | stored whole behind `\1b<fill>\1`, cut in `wrap_band` |
| run-block `script output · N chars` row | follows | follows | one short row, drawn per frame |
| diff card, create/update/delete | **NO** - code stopped at the old width | cut twice, around a half with no bar | rows PADDED to the width and CUT at it in `lua/core/diff_view.lua` |
| diff card, folded (`… +N lines`) and open | the counted row follows; the body rows did not | as above | same cause |
| notices | follows (right-aligned, per frame) | follows | `transcript.rs` `notice_line` |
| jump-to-bottom pill | follows (centred, per frame) | follows | `transcript.rs` `pill_row` |
| tables in an answer | **NO** - stayed 78 cells wide | **broke**: the box wrapped mid-row | `markdown.render` lays a table out at the creation width (`opts.width`) |
| code fences in an answer | follows | follows | `reflow` hands the row over whole; `wrap_card` cuts it |
| markdown rule (`---`) | **NO** - 40 cells at every width | 40 cells | `markdown.render` capped it at 40 and never re-measured |
| status rows (footer) | follows | follows | recomposed each frame from `self.limit` |
| input box | follows | follows | `host.input_editor(…, self.limit, …)` each frame |

So four kinds did not follow, for three different reasons:

1. **padded/cut where the text was made** — the diff card (`diff_view.rows` padded every row to `width`
   and cut long lines at it). A row padded to a width is a row that HOLDS that width.
2. **clipped where the text was made** — a tool call's heading and its preview lines
   (`clip(text, self.limit)`), so the characters were gone before any resize.
3. **laid out where the text was made** — a table (columns fitted to the width) and a markdown rule
   (capped at 40 cells).

## 2. The rule, not the card

The contract now lives in one file, `rust/wa-term/src/blocks.rs`: **a transcript block stores its
CONTENT (lines, and the facts those lines carry — a card's line numbers, a band's palette, a table's
cells and their natural widths) and is drawn by a function of (content, width) at the width the frame
has now.** `KINDS` is the registry: prose, rule, band, card, status, table, preformatted, and the three
rows the transcript reserves (pinned request, notice, pill). Each entry carries the marker that says so
and whether it reflows.

* The registry is **load-bearing**: `transcript.rs` dispatches every marker-carrying row through
  `blocks::marked`, so a new kind is one entry plus its draw rule — not a list beside the code.
* The wrong thing is **hard**: the one kind that does not reflow is named (`Preformatted`, `\1f\1`),
  and `rust/wa-term/tests/block_registry.rs` fails if anything under `lua/` ever emits its marker. A row
  that is finished already has to say so by name, in that file, with that paragraph as the reason.
  Nothing emits it today (asserted, not claimed).
* **A kind cannot go unregistered**: the same test reads every `\1<letter>` in `lua/**/*.lua` and fails
  on one no entry owns.

Moved onto the contract, by commit:

* `3984c3d6` **the diff card**: `diff_view.rows(…, {reflow = true})` hands each row over whole and
  unpadded; a changed row travels behind its band's rest-of-row fill (`\1b<fill>\1`); `transcript.rs`
  cuts it with the card's own bar (`wrap_card`) and paints the rest of every row with that fill, per
  frame. The plain rendering (a log, a captured run) keeps cutting and padding where the text is made —
  there is no frame to follow there, the same rule `markdown.lua`'s fences use.
* `60ee5c95` **the status row**: `METHODS:oneline` marks a one-row summary with `\1c\1`, and the host
  draws it through `clip_row` at the frame's width — the tool heading and its preview lines. A
  maximised window now reads more of the command (95 cells where the base stopped at 78 with `…`).
* `f93d13bf` **the rule**: a markdown `---` is handed over as the rule marker `\1r\1` and expanded at
  draw time to the frame's width.
* **the table**: `markdown.render` hands over the CELLS and each column's NATURAL width — as wide as its
  widest cell, a fact about the words and never about the window — one marker line per row
  (`\1t<type>\1<aligns>\1<widths>\1<cell>…`), and `transcript.rs`'s `table_rows` fits the columns to the
  frame (the rule `fit_columns` used), wraps each cell inside its own column, pads it, and draws the
  box's own rules. Nothing is cut: a narrow column wraps a word and keeps its characters in order.

## 3. The test that keeps it true

`scripts/test-block-resize-pty.mjs` (wired into `scripts/fast.sh` as the row `block-resize-pty`) puts
one block of **every registered kind** on screen through the real binary in a private tmux pty — a typed
request, a `bash` call, a `run` block, a `write`, an answer with a table and a rule, then a scrolled-back
frame for the notice row (`Draft kept` on Ctrl+C with a draft) and the jump-to-bottom pill, and a short
frame for the pinned request row (it stands for the reader's turn only while that turn is above the
viewport) — and resizes 80 -> 140 -> 60 -> 80.

The list of kinds is `scripts/fixtures/block-kinds.json`, which `rust/wa-term/tests/block_registry.rs`
keeps EQUAL to `blocks::KINDS` (names, order, and the one kind nothing produces). Adding a kind to the
registry therefore puts it in the pty row's checks without anyone remembering a list; a kind missing
from the registry fails that test by name; a marker in `lua/` that no kind owns fails it too.

Per kind, at each width:

* nothing is drawn past the frame's last column;
* a row that does not fit is cut ON that column, never left short of it at the old width;
* a rule is as wide as the frame; a status row shows more of itself the wider the window is; a table is
  a rectangle at every width; the notice is right-aligned and the pill is centred, so their columns move
  with the width;
* it **draws differently at 140 than at 80** — the check that catches a block left at the old width;
* going back to 80 draws exactly what the first 80 did (re-cut, never remembered).

**Green: `block-resize pty: 111 ok, 0 failed`** (ten registered kinds). The card's own row is also pinned
by `rust/wa-term/tests/reflow_blocks.rs`, the renderer by `tests/diff-view.lua` (the same rows at 24 and
at 140 columns, no row padded), and the table's layout by `rust/wa-term/tests/table_reflow.rs` (the box
is a rectangle, fits the frame, and a fitted column keeps every character).

## 4. Place, fold state, and what a resize costs

`rust/wa-term/tests/resize_state.rs`:

* a view paged back stays on the same block after a resize, with the pill still on screen;
* a card opened with Ctrl+O has no counting row at 120 or at 60 columns;
* `Transcript::recounts` (a counter added for this) moves **once per width change and never for a frame
  at the same width**.

Measured, 2,000-row transcript, debug build, 16 cores (`--nocapture`):

```
2,000-row transcript: first frame 65.3ms, frame at the same width 35.4ms,
resize (re-wrap all 2,000 rows) 69.6ms, frame after it 34.8ms
```

The resize is one full re-wrap (70 ms for 2,000 rows) and the frames after it do no re-wrap of the chat
at all; what a frame always pays is the visible rows plus the bar. The asserted bound is a second — wide
enough for a loaded node, tight enough to catch a quadratic.

## 5. What is NOT done

**Nothing from the measurement list is left unfixed.** Two limits are worth naming out loud:

* the plain rendering (a log, a captured run, `--once` to a pipe) keeps cutting and padding where the
  text is made — for the card, the rule and the table — because there is no frame there to follow, which
  is the rule fences already lived by. A caller that reads `diff_block(…, width, live)` without the
  fourth argument gets the old rows by design;
* a run block's inner CALL rows (`lua/core/codemode_block.lua` `call_text`) are still clipped at the
  width the call started at. They are one row by contract and are rewritten in place, so they cannot
  wrap; moving them onto the `\1c\1` status marker is the next small item, not a width held in a block.

## 6. Texts to approve

**None.** No model-facing and no operator-facing string changed. The visible differences are where text
is CUT, never what it says: a tool row shows more of the same command in a wider window, a card's code
rejoins, a rule spans the frame, a diff row's band reaches the last column, and a table's box is fitted
to the window instead of breaking. The new strings in this branch are test messages and documentation.

## 7. Proposed FACTORY.md / HANDOVER.md lines (not written)

For `FACTORY.md`, under the factory rules:

```
18. A transcript block stores CONTENT, never a row padded or clipped to a width; the host draws it as a
    function of (content, width) every frame. New kinds are registered in rust/wa-term/src/blocks.rs,
    which is what scripts/fixtures/block-kinds.json and the pty row `block-resize-pty` read: a kind
    added there is measured without anyone remembering a list, and a marker that no kind owns fails
    rust/wa-term/tests/block_registry.rs. "Preformatted" (finished rows) exists and is used by nothing.
```

For `HANDOVER.md`:

```
- A block's content is what a transcript stores; the width is the frame's. New kinds are registered in
  rust/wa-term/src/blocks.rs. Still on the old path: a run block's inner CALL rows
  (lua/core/codemode_block.lua call_text clips at the width the call started) - one row by contract, so
  they want the `\1c\1` status marker next.
```

## 8. Checks run

| row | result |
| --- | --- |
| `cargo test -p wa-term` (all test binaries: 221 unit, `block_registry` 3, `reflow_blocks` 2, `resize_state` 3, `table_reflow` 4, `live_region` 4, `opening` 5) | PASS |
| `tests/diff-view.lua` (through the binary, scratch home) | PASS, 87 checks (was 78: 9 new) |
| `scripts/test-markdown.lua` | PASS, 111 checks (the reflow table now asserts the marker protocol; the plain box is still asserted beside it) |
| `scripts/test-tmp-cleanliness.mjs` (with `WA_BIN`) | PASS, 9 checks - including "every pty row that starts a tmux server does it through the helper (17 files scanned)" |
| `flock -o ~/Work/missions/.suite.lock env WA_FAST_ROWS=/tmp/rows-blocks.txt bash scripts/fast.sh` | **141 checks, 19 failed** - and every failure is named below with its cause; the four rows this branch is about are green in it: `block-resize-pty ok`, `diff-card-pty ok`, `fence-card-pty ok`, `reflow-blocks-pty ok`, and all twelve Lua rows this branch touches pass |

The narrowed run's 19 failures, none of them this branch's:

* **no embedded code-mode assets on this node's test build** (7): `test-codemode-parity.lua`,
  `test-script-writes-show-diff.lua`, `test-edit-aliases.lua`, `run-block-pty`, `run-live-pty`,
  `script-output-pty`, `bash-changes-pty` - each says `codemode_not_enabled` / "code mode is admitted
  for this run".
* **the node's disk headroom, not code** (7): `test-land-sign.lua` says `land: merge: STOPPED (failed):
  host_error: disk_cap_refused_before_launch`; `test-land-resume.lua` says `node nextcloud (binary) is
  failed after 0s: fake: the sentinel refused (disk floor)`; `test-land-plan/marks/until/release/
  resume-19-11` fail on the same refusal (their fixture cannot add a worktree), and `test-build-info`
  fails 3 of 27 for the same reason.
* **load, not code** (1): `esc-stops-pty` fails its subagent timing check ("300 ms idle, 120 ms per unit
  of load") in the parallel run, and passes alone on this tree (18 ok) and on the base (18 ok).
* **the mission runner, not this branch** (1): `mission-amend-resume`.

MEASURED on the base (`/tmp/base-blocks`, a worktree of `bd37681f`, same binary): `test-land-plan.lua`,
`test-land-rows.lua` and `test-land-sign.lua` fail with the same words, and `test-edit-aliases.lua`
with the same `codemode_not_enabled`. So they are red before this branch, not because of it.

No pty row was run against another node's binary, and no test calls the live fleet: every pty here
starts its own tmux server on a private socket with a scratch HOME, and the fixtures are loopback.
