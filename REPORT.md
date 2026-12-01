# drag-selects-in-the-input — click and drag selects text in the input box

VERDICT: **fixed at the cause and verified on a real pty.** A press, a button-motion and a release over
the draft now reach the editor: the crossed cells are highlighted, Ctrl+C says "Copied N characters",
typing replaces the selection, a click clears it — one line, a multi-line draft, wide characters, after
a resize, mid-run. The new row `scripts/test-drag-selects-pty.mjs` is **17 ok / 0 failed** on this tree
and **3 ok / 14 failed** on the base (`origin/main` a9720555), with the same test file and the same
Lua tree.

Two causes, both in the node (`rust/wa-capabilities/src/host.rs`), neither in the editor:

| # | what broke | commit | measured |
| --- | --- | --- | --- |
| 1 | **the box got no mouse press at all** — three chat gestures inserted before the draft's in the keymap table, each ending the dispatch walk with `if !over_transcript { return; }` | `0f663d2ff` (23/11 16:22 -0300, *host: every transient message lands on the notice row (one writer), and a request is its own block*) | at `0f663d2ff^` (`ac0382efe`) the press still moved the cursor and a drag still selected; at `0f663d2ff` a press over the draft does nothing — not even the cursor moves |
| 2 | **the drag was one cell short** — the cell under the pointer was passed as the editor's *exclusive* cursor, so the cell the pointer stops on was never highlighted or copied ("this wor", "Copied 8 characters" for a drag across "this word") | present from the wiring's own commit `a23c79969` (18/11 14:29 -0300), the commit the brief calls known-good, and still there on `main` | measured at 18/11: `highlighted: "this wor"`, `Copied 8`; same at `0f663d2ff^` |

Cause 1 is what Victor saw on his installed build (nothing happens at all). Cause 2 is why even a
working build would have copied the wrong text.

## 1. The measurement (job item 1)

The row drives the REAL binary in a private tmux pty and writes the SGR reports a terminal sends
(`\e[<0;C;RM` press, `\e[<32;C;RM` motion with the button down, `\e[<0;C;Rm` release), then reads the
screen back with `capture-pane -p -e` and asserts on **reverse video** (what a selection is drawn with)
and on the notice row.

| case | base a9720555 | `0f663d2ff^` ac0382efe | `0f663d2ff` | 18/11 a23c79969 | this branch |
| --- | --- | --- | --- | --- | --- |
| A idle, one line: drag across "this word" | FAIL (nothing) | FAIL ("this wor") | FAIL (nothing) | FAIL ("this wor") | **ok** |
| A Ctrl+C → "Copied 9 characters" | FAIL | FAIL (8) | FAIL | FAIL (8) | **ok** |
| F1 typing replaces the selection | FAIL | ok | FAIL | ok | **ok** |
| F2 a click clears the selection | FAIL | FAIL (one short) | FAIL | FAIL | **ok** |
| B multi-line draft, across the line break | FAIL | FAIL (one short) | FAIL | FAIL (one short) | **ok** |
| C wide characters (日本語) | FAIL | FAIL ("日本") | FAIL | FAIL | **ok** |
| D after a resize to 60x30 | FAIL | FAIL | FAIL | FAIL | **ok** |
| E mid-run (the answer held open by the fixture) | FAIL | FAIL | FAIL | FAIL | **ok** |
| G drag out of the box / into the box | FAIL | FAIL | FAIL | FAIL | **ok** |
| row total | **3 ok / 14 failed** | 4 ok / 13 failed | 3 ok / 14 failed | 4 ok / 13 failed | **17 ok / 0 failed** |

How each binary was measured: the base binary was built from a `git stash` of my change in this tree
(22.7 s), `a23c79969` / `ac0382efe` / `0f663d2ff` from a detached worktree of that commit, each run with
its OWN tree as `WASM_AGENT_LUA_ROOT` so binary and Lua match, and every one of them through the same
`scripts/test-drag-selects-pty.mjs` (copied into the old tree, with `scripts/lib/tmux-session.mjs`,
which those trees do not have). The temporary worktrees are removed.

The three "ok" lines on the base are checks that pass because **nothing happens at all**: "the chat
above it gains no selection", "a press in the chat and a drag down into the box stays the chat's
selection" (pre-existing behaviour, unchanged by this branch) and "the fixture served every run".

## 2. The cause, and the one owner (job item 2)

`handle_mouse` walked the keymap's gesture table in order. A transcript gesture whose region test
failed answered with `return` — ending the whole walk, not just its own turn:

```rust
Gesture::PinJump => { if !over_transcript { return; } ... }   // before DraftPress in the table
Gesture::NoticeDismiss | Gesture::JumpBottom => { if !over_transcript { return; } ... }
```

Every press below the output region (the input box) hit `PinJump` first and stopped there. The table's
*order* was the bug, because "which region is this report over" had no single owner.

The fix gives that question one owner, in `host.rs` next to the dispatch:

- `enum Region { Chat, Draft, Neither }` and `fn region_of(nav, row, rows)` — the chat's rows, the rows
  below them, or nothing while the transcript has the keys;
- `fn gesture_applies(gesture, region)` — which of the table's gestures the pointer is over
  (`DraftPress` only in the draft; `PinJump`/`NoticeDismiss`/`JumpBottom`/`ExpandToggle`/`LinkCopy`/
  `BlockCopy`/`TranscriptSelection` only in the chat; `SelectDrag`/`Wheel`/`Hover` are decided by
  the state they act on); `BarJump` answers in every region, exactly as before, because the bar's
  column and track are the transcript's own answer (`bar_press` returns false for anything else) - so
  a press on the thumb still scrolls while the transcript has the keys;

- the Press arm computes the region **once** and `continue`s past a gesture that is not its own, so a
  press can never be swallowed by another region's gesture. The seven per-arm `if !over_transcript`
  tests are gone (two owners gone with them).

The table in `rust/wa-term/src/keymap.rs` still owns which gestures exist, their order and the text
`/keybindings` prints; the node owns which of them a report is over. The wheel and the hover keep their
own tests (they decide on the box's overflow and the copy icon, and never conflicted); the wheel's
`over_box` test is unchanged.

### Also fixed, in the same path

- **the drag is edges-in.** `index_at` answers the index of the character *under* the pointer, which is
  the edge nearer the press; the far edge of that cell is `index + 1`. A drag now selects
  `[anchor, index+1)` when it moves right and `[index, anchor+1)` when it moves left: dragging across
  "word" to the "d" keeps the "d", exactly as Shift+Right over the same cells does. When the pointer
  never leaves the cell it pressed, the drag is a click and the selection ends (`Editor::click`), so a
  click still clears.
- **a drag that leaves the box** (`fn drag_index`): the PRESS decides the region, so a drag that began in
  the box stays the box's — above the box it clamps to the draft's first character, below it to the
  last, the way every editor does, and the chat gains no selection from it. The other way round is
  unchanged and tested: a press in the chat dragged down into the box stays the chat's, clamped to the
  chat's last row.
- a new press clears a stale `box_drag`, so a lost release cannot make the next drag extend an old
  anchor.

## 3. The rest of the job

- **Item 3, same behaviour as the keyboard's selection:** the selection is drawn (the editor's render,
  untouched), typing replaces it (`delete_selection` in `insert`), Ctrl+C copies it and the notice says
  "Copied N characters" (`EditorAction::Copy` → OSC 52 + notice), a click clears it. All four are
  asserted on the pty. **Double-click selects a word: NOT added** — the chat has no double-click word
  selection anywhere (`rg double` finds none in `host.rs`/`transcript.rs`), so the brief's condition
  ("if the transcript already does") is not met and adding a first one here would be a new feature, not
  this fix.
- **Item 4, dragging from the box into the transcript:** the press decides; the selection stays in the
  box and clamps to the draft's start/end. Tested both directions (the second is pre-existing).
- A box drag does **not** copy on release: Ctrl+C copies, which is what Victor's own test does
  ("drag … Ctrl+C says copied N characters").

## 4. Tests

| what | where | result |
| --- | --- | --- |
| the pty row (job item 1's "tests that fail on the base") | `scripts/test-drag-selects-pty.mjs`, wired into `scripts/fast.sh` as `check drag-selects-pty` | base 3/14, this branch **17 ok / 0 failed** |
| the region contract, at the unit level | `host.rs` `mod pointer_region_tests` (3 tests): the box's press list resolves to exactly `[BarJump, DraftPress]` whatever order the program's table answers, the chat's never includes `DraftPress`, and with the transcript's keys the pointer starts nothing | **3 passed** |
| `wa-capabilities` lib tests | `cargo test -p wa-capabilities --lib` | **379 passed, 0 failed** |
| `wa-term` lib tests (the editor half) | `cargo test -p wa-term --lib` | **231 passed, 0 failed** |

No pre-existing failure was found in the suites I ran, so nothing here is hidden behind a base red.
Built and tested on this node (omarchy) only, `CARGO_TARGET_DIR=/home/victor/wasm-agent/target/m-drag-selects-in-the-input`.

## 5. What I did not verify, and what is still open

- **Victor's own terminal (foot)**: my reports are the SGR encoding the row writes; foot's press /
drag / release bytes are decoded by `selection::decode` (`(0,true)`→Press, `(32,true)`→Drag,
`(0|32,false)`→Release) and the unit tests for that decoder are unchanged and green. I did not run
foot itself.
- **Double-click** (above) and **shift-click** are not implemented.
- Found, not fixed (outside this brief): a STICKY notice — the "code mode unavailable" error a test
  build raises — keeps the notice row, so "Copied N characters" is not shown while it is up. The row
  turns code mode off (`WASM_AGENT_CODEMODE=off`) rather than depend on that; the interaction is
  pre-existing and untouched.

## 6. Amendments

None received. `brief.md` carries no `[amendment …]` stamp, so nothing to name as acted on or skipped.

## 7. Commits

One commit on `change/drag-selects-in-the-input`, local only (never pushed, per the brief).
