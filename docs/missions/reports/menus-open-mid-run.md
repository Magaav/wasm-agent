# menus-open-mid-run: a command's menu opens at once; only the choice waits

Victor, 30/11: "/reasoning gets queued after triggered, it should get queued after we open the menu, pick a
different reasoning then select it ... fix it", and the general rule the same day (/auto-compact): "default to
any command should run mid-run. only the said exceptions should be queued".

## What was wrong, in one sentence

A turn runs synchronously: from the reader's Enter until the last token the interpreter is inside the model
call, so a `/reasoning` typed mid-run was left in the input queue and opened only when the turn ended - the
reader had to wait for a whole answer just to LOOK at the levels. The client already knew how to draw a
command's page while Lua is blocked (`host.local_view`, `lua/core/local_views.lua`: `/nodes`, `/mcp`,
`/sessions`, `/login`, `/help`, `/keybindings`), and #147 already had a door that acts on a line mid-turn
(`chat.lua`'s `take_switches`, which switches sessions). What was missing was (a) a published page for the
menus and (b) a place for the PICK.

## The measured table: every `/` command, typed into a running turn

"opens" = the client draws its page at once, while the completion is still held (measured in a pty). "queued"
= it waits in the reader's queue and the REPL runs it after the turn; nothing is lost. `effect` is the field
on the command's row (`lua/core/commands.lua`), read by `commands.effect(name)`.

Base is 42cf4aa92. The three pty-verified cases are marked; the rest of the column is read from the dispatch
in `chat.lua` and the builders in `local_views.lua` (no command has two arms, so the arm IS the answer).

| command | mid-run on 42cf4aa92 | mid-run now | effect on the row |
|---|---|---|---|
| `/session` | queued | queued | now (prints the id; no page to draw) |
| `/sessions` | **opens** (pty, `test-sessions-midrun-pty`) | opens | now |
| `/status` | opens (its own snapshot, since long before) | opens | now |
| `/turns` | queued | queued | now (prints; no page) |
| `/wakes` | queued | queued | now (a paged balloon could be published next) |
| `/undo` | queued | queued | after_turn |
| `/redo` | queued | queued | after_turn |
| `/wake` | queued | queued | now |
| `/vault` | queued | queued | after_turn |
| `/new` | queued | queued | after_turn |
| `/remember` | queued | queued | now (prints; no page) |
| `/recall` | queued | queued | now (prints; no page) |
| `/memories` | queued | queued | now (prints; no page) |
| `/login` | **opens** | opens | now |
| `/model` | **queued** (pty, `test-reasoning-midrun-pty` fails here on the base) | **opens** | next_request |
| `/reasoning`, `/thinking` | **queued** (same pty row) | **opens** | next_request |
| `/provider` | queued | queued | after_turn |
| `/stats` | queued | queued | now (prints; no page) |
| `/icons` | queued | queued | after_turn |
| `/console` | queued | queued | after_turn |
| `/efficiency_report` | queued | queued | now (prints; no page) |
| `/orchestration` | queued | queued | after_turn |
| `/update` | queued | queued | after_turn |
| `/merge`, `/merge all` | queued | queued | after_turn |
| `/bind`, `/unbind` | queued | queued | after_turn |
| `/nodes` | **opens** | opens | now |
| `/accept`, `/promote`, `/demote`, `/revoke` | queued | queued | after_turn |
| `/restart` | queued | queued | after_turn |
| `/hooks` | queued | queued | now (prints; no page) |
| `/approve` | opens when its page was published (an earlier `/approve` review this session) | same | after_turn (a decision is applied by the interpreter) |
| `/reload` | **queued** (pty, `test-reasoning-midrun-pty` holds it) | queued | after_turn |
| `/mcp` | **opens** | opens | now (its on/off switch is after_turn) |
| `/keybindings` | opens | opens | now |
| `/plugins` | queued | queued | after_turn |
| `/help` | **opens** | opens | now |
| `/exit`, `/quit` | queued | queued | after_turn |
| `!<command>` (bash mode) | queued | queued | (a mode, not a command) |

So: 8 commands opened mid-run on the base, 11 now. The base behaviour of the three the report is about
(`/reasoning`, `/thinking`, `/model`) is the defect, measured.

## The rule, in one place

`lua/core/commands.lua` now carries the answer on each row - one field, not an `if` per command:

* `effect = "now"` (the default, and what an unknown name gets): the answer is the reader's at once.
* `effect = "next_request"`: the pick is RECORDED at once and the next request carries it. `/reasoning`,
  `/thinking` and `/model`, and only those. A run pins its model and its reasoning level at its start
  (`provider.pin`), so the request in flight - its body, its prompt prefix - is untouched.
* `effect = "after_turn"`: the effect cannot land while the interpreter is inside the model call, or it would
  change what the running turn is doing. Each row carries `why` (one reason), and `commands.after_turn()`
  reads the list from the rows. The twenty: `/undo` `/redo` (they rewrite files the turn may be writing),
  `/new` (moves the REPL; the turn owns its session), `/vault` `/login` `/provider` (the credential lane the
  turn is pinned to), `/bind` `/unbind` `/accept` `/promote` `/demote` `/revoke` (access with another node),
  `/update` `/restart` `/exit` (the process itself), `/reload` (the command layer being executed), `/merge`
  `/merge all` (the tree the turn lives in), `/mcp` `/approve` `/plugins` `/icons` `/console` `/orchestration`
  (switches the turn or the reader's screen already read).
* `menu = true`: the command's page is published for the client, so it opens mid-run. `commands.menus()`
  answers the list and `scripts/test-menus-midrun.lua` refuses a menu with no builder, or a published page
  that is not a command this registry promises.

A command that only PRINTS (`/turns`, `/stats`, `/memories`, `/session`, `/efficiency_report`, `/hooks`,
`/wakes`) says "now" on its row and still queues, because there is no page for the client to draw and the
interpreter is the only side that can run its arm. That is the honest shape of this slice: the field records
the intent, the channel is what a print-only command does not have yet. They are not in the after_turn list
for that reason - the intent is that they run, and the next slice is a page each.

## What the pick does

`scripts/test-reasoning-midrun-pty.mjs`, one real `wa chat` in a pty, the provider fixture holding a completion
until the test releases it:

1. `/reasoning` typed mid-run puts `Reasoning`, the three levels and the `current` mark on screen while the
   completion is held (on the base this check fails: nothing opens).
2. Esc closes it; nothing is queued and nothing is printed after the turn.
3. A different level picked there says ONE line - `reasoning: max from the next request` - the request in
   flight still carries `reasoning_effort: high` (the level it was pinned to), and the NEXT request carries
   `max`. The footer shows `deepseek-v4.1-flash·max` after the turn.
4. `/model` opens mid-run from the catalogue the session already read; `/sessions` opens by the same rule.
5. `/reload` does not open mid-run and still runs after the turn. The brief's `/compact` row is   `/reload` here: this tree has no `/compact` (`rg compact lua/core/commands.lua` finds no row and no   arm), so the row that holds "a queued command still runs after the turn" uses the nearest command   whose effect must wait and whose answer is a page on screen (`Reload`). The property is the same one   the brief asks for: queued, not lost.

The pick travels the door #147 opened, not a second one: the page's option carries `run = "/reasoning max"`,
the client queues that line, and `chat.lua`'s `take_switches` - the function that already switches sessions
mid-turn - applies it at the round boundary, writes the setting the NEXT request is pinned from, redraws the
footer and prints the one sentence (`model_cli.apply`, which is also what the between-runs arm calls, so the
line means the same thing wherever it is read).

## The amendment, and what the measurement says

**Amendment 2026-12-01T00:02:56Z** (acted on): "/sessions typed mid-run is queued too ... it must open at
once mid-run ... add it to the pty tests and to the table".

Acted on: `/sessions` is now a check inside `scripts/test-reasoning-midrun-pty.mjs` (one rule for every page)
and a row of the table above.

Measured, and reported because the amendment's premise does not hold on this base: `/sessions` already opened
mid-run before this change. `scripts/test-sessions-midrun-pty.mjs` (landed 28/11) is 10 ok / 0 failed against
the base tree at 42cf4aa92 - it measures the open, the Esc, the reopen, and that the held turn keeps running
across all of it - and 10 ok / 0 failed on this branch. Nothing was changed for it beyond the row and the
check; #147's switch is the half that already worked, as the amendment says, and the page half was already
there too.

## Files

* `lua/core/commands.lua` - `effect`/`why`/`menu` on the rows; `M.row`, `M.effect`, `M.menus`,
  `M.after_turn`, `M.EFFECTS`; `/reload`'s row was nested inside `/approve`'s table (a missing brace, so
  the registry never held it) and is a row of its own now.
* `lua/core/model_cli.lua` - one `M.page(name, opts)` for both renderers (the blocking walk and the
  published page), `M.apply(name, choice, io)` with the one sentence, `M.run(line, io)` for the arm.
* `lua/core/local_views.lua` - the builders for `/reasoning`, `/thinking`, `/model`, built with `cached` on.
* `lua/core/provider.lua` - `list_models(id, {cached = true})` never asks the network, and the catalogue
  cache moved to the core store (`reload.state("provider")`): `dofile` gives every module its own copy of
  provider.lua, so a module-local cache was one the page builder could never see.
* `lua/core/chat.lua` - the mid-turn door applies an `effect = "next_request"` line, and the idle arm now
  takes a choice as well as opening the menu.
* `lua/core/cli_input.lua`, `docs/HOST.md` - the queue rule, said where it is read.
* `scripts/test-menus-midrun.lua` (155 checks), `scripts/test-reasoning-midrun-pty.mjs` (20 checks), and the
  pty row registered in `scripts/fast.sh`.

## Limits, said plainly

* `/model` opens mid-run once its catalogue has been read in this session (a `/model` between runs, or any
  `list_models` call); before that it declines to publish a page and the line queues as it did. `/reasoning`
  always opens.
* A pick made mid-run is applied when the interpreter next runs - the round boundary of the turn (a turn with
  tool rounds) or its first streamed event. With a completion that is held and then answers in one round, the
  notice lands as the answer arrives, which is the earliest moment this side exists to say it.
* The page marks `current` on the level the SETTINGS hold - for the reader who just picked, the level the next
  request will carry. The level the turn in flight uses is in the notice line's words ("from the next
  request"), not on the page.
* Nothing here re-sends, re-pins or edits a request already sent, and no prompt prefix moves: the proof is the
  held request's own `reasoning_effort` in the pty row.
* The rows ran with this tree's Lua through the installed binary (`wasm-agent v0.1.3 · vafa07cfd`); no Rust
  file changed, so no tree binary was built for them. `scripts/test-cli-input.lua` fails 5 of 24 checks with
  that binary on the base tree too (measured) - it is outside this change and already out of the fast path.
