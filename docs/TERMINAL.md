# The terminal: the inline console and the fullscreen transcript

`wa chat` draws on a terminal it owns. There are two ways it can do that, and the difference is
*where the output region is*, never how the input behaves:

- **inline** (the default today, and the fallback always available): the chat is drawn into a scroll
  region above a pinned input box (`rust/wa-term/src/transcript.rs`, `terminal_editor.rs`, driven by
  `lua/core/cli_view.lua`). The terminal's own scrollback still holds whatever was printed before the
  frame existed, and the wheel moves the chat one row per mouse report (a notch is several: the
  terminal's `multiplier`).
- **fullscreen** (pi's console): the alternate screen belongs to the program for the length of the
  session, the transcript fills everything above the input box, and the reader scrolls it while the
  agent keeps streaming (`rust/wa-term/src/scroll/`). Below the transcript nothing moves: the same
  input box, the same status line the ticker writes, the same footer with the model on the right.

The inline console is unchanged byte for byte, and the fullscreen console cannot run unless a caller
chooses it: `scroll::Console::frame` returns an empty string in `Mode::Inline`, `enter`/`leave` return
nothing at all, and `feed` hands every byte back to the caller. A pipe, a dumb terminal or an old
binary therefore behaves exactly as it did before this existed.

## The inline transcript's scrollbar and copy icons

The inline transcript has the same bar as the fullscreen console, from the same code: the last column
of the output region, `auto` (shown when the chat is taller than the region) / `always` / `hidden`
through `WA_TUI_SCROLLBAR`, and `scroll::chat`'s `thumb`/`fit` arithmetic rather than a second
implementation of it (#115). It costs one column - the text wraps one column narrower while it is
shown - and the decision is kept between frames, because re-deciding it per frame would re-wrap the
whole chat twice on every keystroke. The total the thumb is sized from is cached per block: a write
dirties one block's count, never the chat's.

`Transcript::text_width` is the ONE answer to "how many columns does a row's content get, given the
scrollbar": the region's width while no bar is drawn, one less while one is. The chat's wrap, the
bar's own `fit`, the copy selection and the pinned request's row all ask it. A row that works the
number out for itself is a row that can paint over the bar's column - which is what the pinned
request did until 03/12, and every chat row had not.

A fenced block in the transcript carries a copy icon in front of its title row, `⧉` (#114).
`lua/core/markdown.lua` returns where each fence's title landed and what the block holds;
`cli_view`'s `markdown` hands those markers to `host.transcript_copy` immediately before the write
that draws them, and `wa_term::transcript` answers a mouse press in the icon's cells with the content
(OSC 52, `wa_term::selection::osc52`) - a press anywhere else starts a selection, so one gesture has
one meaning. The rows are the drawn frame's, so a scrolled or folded-away icon is not clickable.

## The notice floats over the chat

Every transient TUI message - `Copied 12 characters`, a paste, `Draft kept`, a refusal - is ONE
thing in ONE place: `Transcript::notice` (`rust/wa-term/src/transcript.rs`), written by the host's
`say` and by nothing else. It is an OVERLAY: painted over the top row of the output region, centred,
`(width - len) / 2` blank cells to its left, for two seconds (`NOTICE_MS`) or until the next key
when it is an error. It takes no row of its own.

That is the whole point, and it was measured the hard way (Victor, 26/11): as a reserved row the
message made the region one row shorter while it showed, so with the chat scrolled up out of the
bottom the whole conversation moved down a row when it appeared and back up when it went - twice per
copy. Now the chat's rows, the scroll position, the pinned request and the copy icons' click targets
are the bytes they were before the message and after it; only the cells the message covers change.

It is a BALLOON - a divider, its title (`Copied`), the words centred under it, a divider - and
EVERY one of its rows is the region's whole width, the scrollbar's column included: it covers
everything on the rows it takes, at every scroll position - the top of the chat, the middle, the
bottom - and nothing of the frame under it is written there. `Transcript::balloon_covers` is the one
owner of "this row is the balloon's", asked by every writer that draws into the region after the chat
does (`render`, `bar_frame`). A press on a row it covers takes it away (`on_notice`), the same way a
key does.

## Layout

Bottom up on a screen of `H` rows (`Console::frame` pins the editor and takes the rest):

| rows | owner |
| --- | --- |
| `1 .. Editor::out_bottom()` | the transcript: chat, marker row, scrollbar column |
| `out_bottom()+1` | the status line, while a run is in flight (the host's ticker owns it) |
| `.. H-3 .. H` | the input box: top border, up to three draft rows, bottom border |
| `H` | the footer: hints or the last run's numbers on the left, the model on the right |

That is `editor.row = H - 1` and the same `out_bottom()` the inline console already draws into, so the
box, the slash menu, a panel, queued steering lines and the rebuild row all keep working untouched.

Both heights are re-derived on every frame, so a resize moves the chat's region with the box. The
frame only writes rows whose text changed (a full clear on a size change), which is what makes a
streaming answer cost the rows that grew instead of the whole screen.

## The status row does not blink

The run-status line used to disappear and come back on every tool call: `cli_view`'s `clear` erased
the status row (`\27[2K`) before *any* transcript write, and the line was drawn again a moment later.
On a screen the status line has a row of its own, so that erase was never needed - nothing else
writes there - and the pair of writes is what a reader saw as a blink.

What the view does now, and what the tests pin:

- `clear` leaves that row alone on a screen; the inline layout (where the status line shares the
  reader's row) keeps its bounded blanking exactly as it was.
- `status_draw` updates the row in place: address, the line, a pad over the columns the last frame
  drew, then `\27[K` for the tail a wider mark may have left - the same rule `ticker_frame` follows
  in `wa-capabilities`.
- The line is taken off its row once, where a run ends (`status_blank`), not before every write.
- Each frame - a transcript write plus the status, footer and session-status-content redraws that
  follow it - is wrapped in synchronized output (DEC private mode 2026: `\27[?2026h` … `\27[?2026l`).
  A terminal that implements the mode paints the frame as one update; one that does not ignores both
  sequences and behaves as it did. A frame that writes nothing emits neither.
- `rust/wa-term`'s editor leaves the status row alone for the same reason (`Editor::render`: "left
  alone: the ticker owns it"), so the host's transcript redraw does not disturb it either.
- `WASM_AGENT_CLI_SYNC=off` turns the frames off (the knob beside `WASM_AGENT_CLI_FRAME` and
  `WASM_AGENT_CLI_TICKER`) for a terminal whose mode-2026 support is worse than the tearing it
  prevents. It turns off the frames only: the erase is gone either way, so the blink does not come
  back with the knob.

`scripts/test-cli-view.lua` measures it: a scripted turn of ten tool calls on the boxed layout, one
check per frame that the line is still on its row, and **zero** `\27[2K` writes to that row. Putting
the erase back makes four of those checks fail, with one erase per tool call.

## Keys

**The list is a command, and it is generated.** `/keybindings` prints every special key the console
handles - the draft's, the slash menu's, the transcript's blocks, a panel page, the pointer and the two
the reader thread takes before the draft - grouped by surface, with what each one does. It is not a
document kept beside the code: the rows come from `rust/wa-term/src/keymap.rs`, the table the
dispatchers themselves read (`Editor::feed` answers through `keymap::draft_byte`/`draft_seq`,
`NavDecoder` through `nav_seq`, `Panel::feed` through `panel_seq`, the reader thread's pointer routing
through `keymap::gestures`), and the fullscreen console's rows are generated from the settings that
console obeys. So a key cannot be listed without being obeyed, or obeyed without being listed:
`every_row_is_dispatched` and `every_act_has_a_row` assert one direction each, and
`no_key_outside_the_table_does_anything` asserts the other - every control byte without a row leaves
the draft untouched. Ctrl+X is redo, by design (operator 18/11), and it says so in the list.

The fullscreen console's own keys, bound by default:

| key | action |
| --- | --- |
| PageUp / PageDown | one page: the transcript's height less one row, so a row of context stays |
| Ctrl+Home | the oldest row |
| Ctrl+End | the newest row, and follow new output again |
| Ctrl+O | collapse/expand tool output (collapsed by default: the tool's own line, two lines, `… +N lines`) |
| Ctrl+T | collapse/expand thinking (collapsed by default: the title and `… +N lines`) |

Half-page and line scrolling exist and are **unbound by default**, because the chords that suit them
(Ctrl+U, Alt+V, …) belong to the draft until an operator says otherwise:

```text
WA_TUI_KEYS=alt+v=half-page-down,ctrl+u=line-up,pageup=none
```

Actions: `page-up`, `page-down`, `half-page-up`, `half-page-down`, `line-up`, `line-down`, `top`,
`bottom`, `toggle-tools`, `toggle-thinking`, and `none` to unbind. Key names:
`pageup`, `pagedown`, `home`, `end`, `ctrl+home`, `ctrl+end`, `up`, `down`, `shift+up`, `shift+down`,
`ctrl+u`, `ctrl+d`, `ctrl+y`, `alt+v`, `ctrl+o`, `ctrl+t`, `f5`, `f6`.

Every other byte - every letter, every editor chord, a lone Esc, an unknown escape sequence - is
forwarded to the input editor exactly as read. The chat can only take a key an operator bound to it
(or one of the five above); Ctrl+C stays the editor's interrupt, Eof stays Ctrl+D, and the slash menu,
history recall, undo/redo, paste and bash mode are untouched. A mouse report is not a key: wheel
reports never reach the draft.

### Fleet in `wa chat`

Press **Left** on an empty chat draft to use the whole terminal for Fleet, even during a run.
Left still edits a nonempty draft. **Up/Down** move between rows; **Enter** switches to a local
session through `/session` or opens a peer's live **read-only** watch. In a watch, **Up/Down**
scroll, **Enter** follows the latest output again and **Left** returns to Fleet. **Esc** closes
either screen without interrupting the chat underneath.

The current session stays available even when idle. Other sessions are live runs grouped by node,
not the newest conversations. The list refreshes as nodes answer. Offline nodes, refusals and
older nodes without inventory support are not counted as idle. Both listing and watching use the
master-only [session watch](SESSION-WATCH.md); remote output never becomes local input.

## Scrolling, the marker, the wheel and the scrollbar

The position is kept as **rows above the bottom** (`Chat::scrolled`), and output that arrives while the
reader is scrolled up adds its rows to it: the first visible row keeps showing the same text. What
cannot be seen is counted on the last row as `↓ N new lines` (the rows that arrived, at the current
width and folds). Ctrl+End - or a PageDown that reaches the end, or the wheel down - returns to
following, and the marker goes.

The wheel scrolls `WA_TUI_WHEEL_LINES` rows per event: `auto` (three, the inline console's own step)
or a number. The scrollbar takes the right column: `auto` (only when the transcript overflows),
`always`, or `hidden`; the text re-wraps one column narrower while it is shown.

### The scrollbar is a bar, and the mouse works on it

The operator, 13/11 ~06:50: the track was drawn with breaks instead of one line, and it ignored the
mouse. It is now pi's TUI bar (`packages/tui`: `getScrollbarGeometry`, `paintScrollbar`,
`handleScrollbarMouseEvent`), in `rust/wa-term/src/scroll/bar.rs`, and both transcripts draw from that
one model:

| row of the track | glyph | what it is |
| --- | --- | --- |
| the thumb, at rest | `┃` U+2503 | a heavy stroke that *joins* the light track it sits on |
| the thumb, pointer on it | `█` U+2588 | a block: thicker, and brighter (204,204,204) |
| everything else | `│` U+2502 | the track, dim (80,80,80), on **every** row of the region |

- **Continuous.** One glyph per row, from the region's first row to its last (`Bar::cells` is total in
  the track's height), and the render writes that cell again at an absolute column - `ESC [ row ;
  width H` - after the row's text. A row whose text a terminal draws wider than `cell_width` counts it
  used to wrap the glyph onto the next line, which is what left air in the column; an absolute write
  cannot wrap.
- **A click on the track jumps there**, with the thumb's middle under the pointer, and starts a drag;
  **a drag on the thumb** moves it with the grab it took (pi's `Math.floor(thumbHeight / 2)` for a
  press on the track, `y - thumbTop` for a press on the thumb). Rows of content per track row are
  `(total - track) / (track - thumb)`, rounded to the nearest row and clamped at both ends. At the
  bottom the transcript follows new output again.
- **A press anywhere else is still a text selection**, and a press while a panel is open (the balloon,
  the slash menu, `/status`) belongs to the panel: the bar is one column, not a mode.
- **Hover thickens, leaving thins.** The thumb is `█` while the pointer is on the bar's column and
  `┃` again when it leaves. Only the flip redraws: a pointer that stays on one side costs no frame.

The terminal's mouse modes are on **only while `wa chat` owns the screen** and are restored on the way
out: `host.input_editor` turns on `1002` (button events: press, drag, wheel), `1003` (any motion, which
is what hover needs) and `1006` (SGR) when it takes the frame, `host.restore_input`/`scroll::Guard`
turn them off in the reverse order, and the fullscreen console's `install_panic_restore` does the same
before a panic prints. **Shift+drag is still the terminal's own selection** - no mode above takes it,
because the terminal keeps a shift-modified drag for itself, which is how output text is copied.
The `1003` reports cost one comparison each: a motion report that matches nothing reaches no redraw
and no key (`a_press_on_the_bar_scrolls_it_and_starts_no_selection`).

## Settings, in the node's config

The node's config file is `<config>/env`, `KEY=VALUE` per line, loaded into the process environment at
startup (`load_env_file` in `rust/wa-host/src/main.rs`), which is how the console's existing knobs
already work (`WASM_AGENT_CLI_EDITOR`, `WASM_AGENT_CLI_FRAME`). The fullscreen transcript reads:

```text
WA_TUI_FULLSCREEN=on            # on | off (default on)
WA_TUI=inline                   # inline | fullscreen: overrules the setting above
WA_TUI_SCROLLBAR=auto           # auto | always | hidden
WA_TUI_WHEEL_LINES=auto         # auto | a positive number of rows
WA_TUI_KEYS=...                 # key=action, key=action, key=none
```

The fallback is chosen in this order: `--inline` on the command line, then `WA_TUI=inline`, then "no
terminal" (a pipe or a redirected stream cannot be fullscreened), then `WA_TUI_FULLSCREEN`. A value
that does not parse is left at its default and named in `Settings::warnings` - a knob that was ignored
is not a knob that was applied.

## Giving the terminal back

`scroll::Guard::arm(mode)` restores the terminal on `Drop` - a normal exit, an early `return`, or a
panic unwinding - and is idempotent, so an explicit `leave()` and the drop cannot fight.
`scroll::install_panic_restore(mode)` additionally gives the screen back *before* a panic's message is
printed, because a panic on the alternate screen leaves a blank screen with no cursor, which is the one
failure a terminal program must not have. Ctrl+C is not a restore path of its own: it reaches the
editor, the editor answers `Interrupt`/`Eof`, and the session ends through the same guard.

Leaving writes, in order: mouse reports off, bracketed paste off, cursor visible, attributes reset,
alternate screen off (which brings back the shell's screen exactly as it was). `scroll::vt::Vt` asserts
that in the tests: it keeps both screens and gives the shell's back.

## Tests

`cargo test -p wa-term scroll::` (also run by `bash scripts/fast.sh`, which tests `wa-term` whenever it
changes). The render tests drive the real seam - `Console::feed` with the bytes a terminal sends,
`Console::write` with output, `Console::frame` with a real `Editor` - and read a fixed-size virtual
terminal (`scroll/vt.rs`) instead of the escape bytes, so what is asserted is the screen a reader would
see: scroll position, follow mode, the marker, both folds, a resize, the wheel, the scrollbar, the
status row, the inline fallback and the restore. `scroll/settings.rs`, `scroll/keys.rs`,
`scroll/bar.rs` and `scroll/chat.rs` carry the unit tests for the knobs, the decoder, the bar (its
continuity at every height, `click -> offset`, `drag -> offset`, the hover state) and the scroll
arithmetic. The bar's own render snapshot is `a_frame_of_the_bar_is_the_screen_a_reader_sees`, and the
inline transcript's side of the same bar is in `transcript.rs` (`the_bars_column_takes_a_click_and_a_drag_and_nothing_else_is_the_bars`,
`every_row_of_the_track_writes_its_glyph_at_the_columns_own_position`) plus its routing test in
`wa-capabilities/src/host.rs` (`a_press_on_the_bar_scrolls_it_and_starts_no_selection`).

## How the node runs it: one program per console

`wa` does not link `rust/wa-term`. It runs the `wa-term` PROGRAM found beside its own executable (there is no
override) and speaks `wa-term-proto` to it: one JSON line per call on the program's stdin, one reply line on its
stdout (`rust/wa-capabilities/src/screen.rs`). The program owns the transcript, the input box, the panels, the
keymap, the selection and the opening; the node keeps the terminal itself - raw mode, the key reader thread
(`console_reader` in `rust/wa-capabilities/src/host.rs`) and the write of every frame (`tty::write_now`, one
synchronized update where supported).

- **Windows terminal, not the window.** Run plain `wa` in an interactive terminal using the installation's
  command shim. `wa ui` opens the graphical client. A legacy managed guest needs its original home and a
  verified matching `wa.exe` and `wa-term.exe` pair; do not install a second default or copy a renderer into
  an old installation. See [managed recovery](ONBOARDING.md#recovery).
- **Windows paste.** In a draft, use Ctrl+V, or **Alt+V** if the terminal intercepts Ctrl+V.
  No terminal settings change is needed. Try Win+Shift+S, capture a region, then Alt+V:
  expect one `[Image #1]` and the capture dimensions. Undo it with Ctrl+Z. Paste two lines
  of Unicode text; both should stay in the draft until you submit. WA reads the local
  clipboard only on request. `WA_CLIPBOARD=off` disables WA's reads, not the terminal's
  own text paste. A clipboard image takes precedence over text.
- **Idle frames and keys.** A Windows console input event can be a key release or resize with no bytes to
  read. In raw mode one worker reads stdin on demand while the editor waits for bytes or its next frame,
  just as on Unix. A timeout does not queue another read. Stop cancels only that worker's pending I/O;
  restart refuses `terminal_reader_still_active` rather than passing a busy console to the next process.
  To validate on Windows, open a fresh guest terminal (at least 60×14, colour and opening enabled). Without
  typing, watch the opening finish and resize the window. Check that `/hel` offers `/help`, a single Esc
  dismisses the menu, arrow keys and multiline paste work, and exiting restores the shell's echo. A
  cross-build alone cannot establish any of these observations.

- **One program per console session.** The console's `Screen` starts it on its first call and keeps it for the
  session; nothing else in the binary starts one. `wa:terminal` built a second client (`screen::document`) and so a
  second program painting an invisible transcript; it had no consumer but its own fixture and was removed on
  14/12 (console-stream-2). Row: `scripts/test-one-wa-term.py` counts the `wa-term` processes under a console.
- **One pair.** The handshake compares protocol numbers (`wa-term-proto` `PROTOCOL`). A program of another
  protocol is refused by name, once - `term_protocol_mismatch` with both numbers - followed by one line that says
  to install `wa` and `wa-term` from one build, and the console goes on with plain lines
  (`scripts/test-term-pair-mismatch.py`). Every installer carries the pair; `scripts/fleet-install.sh`, which
  installs `wa` alone, refuses a `wa` whose `term_protocol=` (`wa --build-info`) differs from the `wa-term` beside
  it (`scripts/test-install-guards.sh`).
- **The wire goes both ways (protocol 3, 14/12).** The node's hello names a wire. On the default, `stream`, every
  call carries a `seq`; a call whose answer nobody reads (a write, a block, `clean`'s `dirty false`) is queued for a
  writer thread and NOT waited for - the Lua turn never blocks on the program for a write - and the program
  acknowledges those in batches (`ack`, once it has read everything sent so far). A reader thread drains the
  program's stdout whatever the turn is doing, so a full pipe in either direction is never a deadlock
  (`term_remote` `a_full_pipe_both_ways_does_not_deadlock`). The program SPEAKS FIRST when only time changed the
  screen: a notice whose two seconds are up (`notice_expired`) and a spawned-agents strip that would slide
  (`editor_tick`). Its clock only LOOKS - it changes nothing - and the node answers the event with the one real call
  (`expire_notice`, `editor_tick`) under its console lock, so nothing changes between two calls of one frame. The
  program also carries `code` (the last block is a code block) on every answer and ack. That replaced the node's
  8 Hz wire poll (`expire_notice`, `editor_tick`, `last_is_code` on every idle wait): an idle console went from
  20.8 wire calls a second to 1.4 (measured, console-stream-2 REPORT.md). `dirty` is read after the calls already
  sent are applied, so a write still in the pipe is never taken for "nothing to draw".
- **Transient bands after multiline Enter.** Start just one chat with `WA_FRAME_TRACE=1 wa chat`;
  omit the variable on the next launch to disable (default). Independent of wire tracing. First layout
  creates `<home>/.wasm-agent/term-frame-<pid>.trace` exclusively (no overwrite; open failure disables).
  Remove after inspection. At most 512 layout records per process, not triggered by input. `at_us` is
  monotonic from trace start; `layout_us` measures assembly, not tty flush or desktop presentation.
  Geometry includes editor height and previous/requested scroll bottoms (top 1; zero means no output).
  `invalidate` means layout forced a redraw for a region change. `changed` is the transcript repaint
  range, not a content diff. `blank` estimates whitespace-only rows among the first 256, before overlays,
  excluding separate scrollbar writes. Ranges are inclusive, one-based; `-` none, `?` unrecognized paint.
  No text, keys, paths, prompts or hashes. Timing and layout can still reveal activity; tracing adds I/O.
- **The old wire for one release.** While the file `<home>/.wasm-agent/term-wire.reply` EXISTS when a console starts,
  it speaks the `reply` wire instead - one call, one answer, in turn, and the poll - exactly the path of protocol
  2. `touch` it and restart the chat to switch a bad stream wire off; remove it to come back. A file, like
  `term-wire.trace`: there is no environment switch. A `wa-term` of protocol 2 is refused by name on either wire
  (`term_protocol_mismatch`, both numbers).
- **The fullscreen console has no caller yet.** `scroll::Console`, `Guard::arm` and `install_panic_restore` are
  built and tested, but nothing selects `Mode::Fullscreen` for the transcript - the node uses the alternate screen
  only for the opening. Wiring it is now the program's work (`Session` in `rust/wa-term/src/session.rs`, behind a
  wire method), not the node's `console_reader`, which no longer holds the transcript.
