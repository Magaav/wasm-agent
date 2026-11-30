# undo-polish: a second /undo says the truth, and redo's guard reads the right machine

Mission `undo-polish` (Fable, 23/11), branch `change/undo-polish`, base `4287aae1`.
Worktree `/home/victor/Work/missions/undo-polish/wt`. Commits: `574f2611` (redo's guard), `b910fbd4`
(the second /undo answer, the /redo door, the answer rows), `08ceef88` (the pty row reads the wrapped
answer through the card's frame). Everything below was measured on
this node; every claim names the commit that implements it.

## 1. The two premises, re-measured

**Premise A - a second /undo refuses `version_moved`.** Confirmed, with the base's own words. A script
(`/tmp/measure-second-undo.lua`: record one change, apply it, `/undo` twice) run against a worktree of
`4287aae1` printed, and still prints on the base:

```
FIRST  ok=true category=undone
     undo: /tmp/meas-VcFT/measured.txt (this node) - version 2c8b08da5ce6
SECOND ok=false category=version_moved
     undo: refused (version_moved) - the file is not what that turn left there
       changed_since_turn:/tmp/meas-VcFT/measured.txt
```

Cause, read rather than guessed: `changeset.check` (`lua/core/changeset.lua:474`) compares each file with
what the turn LEFT there (`unchanged(file, left)`, `changeset.lua:134`), and after a successful undo the
file holds the turn's *before* text. So the guard's `changed_since_turn` is literally true and reads like
a failure.

**Premise B - `changeset.redo` reads every file with `host.read_file(file.path)`.** Confirmed at
`lua/core/changeset.lua` in `M.redo` (base, the loop before `M.apply_all`):

```lua
for index, file in ipairs(entry.files) do
  local now = host.read_file and host.read_file(file.path)   -- LOCAL, also for a file on a peer
  if now ~= nil and now ~= back[index] then return nil, "changed_since_undo:" .. file.path end
end
```

A missing local file (`now == nil`) skipped the check entirely, and `M.apply_all` then wrote through the
peer transport - a redo that clobbers a peer's file with no check at all. Measured on the base, not only
read: `scripts/test-redo-remote.lua` (new) fails there at its first peer case with
`the redo asks the peer rather than a local file of the same path: changed_since_undo:/tmp/.../a/notes.txt`
- the guard had judged the LOCAL decoy.

**One premise in the brief was wrong, and the correction is the reason the pty row now passes.** The
ADDED note says "the chat clips a command-output row to the terminal width". Measured at 60 columns: the
chat does NOT clip it - the host WRAPS the answer inside its card (the wrap carries the card's own
border: `... already put ┃` / `back (...)`), and every character is still on screen. What the old pty row
measured was a one-row read of a WRAPPED answer: at 110 columns a longer scratch path pushed `version
<hex>` onto the second physical row and the check - `capture().find(row => row.includes('undo:'))` -
never saw it. (Remeasured in a fast.sh run: the card's own right border sits where the text breaks -
`.../wa-fa|` then `  st-4Wiayh/...` - so a reader of the screen has to read the block, not the row, and
the test now does: `08ceef88`, which is why the 60-column row is green in the suite run below.) (`docs/missions/reports/undo-rows-fast-env.md:11`, `:30`, `:94`; that fix moved the window to
200 columns and kept the one-row read). A wrap is still a real loss for a reader who scans one row, so the
reorder the brief asked for is in: the verdict, the version and the node now come first (`b910fbd4`).

## 2. What changed

### 2.1 The second /undo is an answer (`undo_command.lua`, `b910fbd4`)

`M.run` keeps `changeset.check` as the authority. Only when its refusal is `changed_since_turn:` /
`missing_since_turn:` does it measure, for EVERY file, whether the file already holds its recorded
`before` version - the store addresses every text by its own sha256, so `file.before` IS the version to
compare, and every file is read through the same transport the undo uses (a peer by digest). Only then:

```
undo: nothing to undo - the last change is already put back (<path>, <where>)
```

with `category = "nothing_to_undo"` and `reason = "already_put_back"`. Unknown is not yes: a file the
record could not keep (`recorded == false`), one carrying its own `reason`, a node that will not answer,
or ANY file not already at its before version keeps the honest refusal (`version_moved`,
`node_unreachable`, ...). A second /undo changes no file.

### 2.2 Walking back is NOT built, and it needs a cursor

Asked to decide by measurement: a second /undo must NOT walk back to the change before. Measured:
`memory.last_change_turn` (`lua/core/memory.lua:1534`) takes only a session id and answers the newest
row with changes; nothing records that a change was undone (`undo_command.run` writes no turn, and
`changeset` has no undone marker). So "the change before this one" is not a question the ledger can
answer: it needs a per-session cursor (the turn a command last settled, stored with the session or as a
row), and that is a separate item. Not built here.

### 2.3 Redo's guard asks the node that holds the file (`574f2611`)

`unchanged(file, left)` grew a `since` word and is now the ONE guard for both directions
(`lua/core/changeset.lua`): undo checks the file against the turn's after-text and refuses
`changed_since_turn`; redo checks it against the before-text (what the undo put back) and refuses
`changed_since_undo`. Both go through `file_transport`, so a remote entry is compared with the PEER's own
digest and a file that is *not there* is refused (`missing_since_turn` / `missing_since_undo`) instead of
skipping the check:

```lua
for index, file in ipairs(entry.files) do
  local ok, cannot = unchanged(file, back[index], "undo")
  if not ok then return nil, cannot end
end
```

### 2.4 The /redo door, in the chat and in /help (`b910fbd4`)

- `lua/core/undo_command.lua`: `M.redo(opts)` - the same shape as `M.run` (`newest_entry`, the shared
transport, verification against the record's own address, the same `lines` contract).
- `lua/core/commands.lua`: a `/redo` row (so `/help` and the slash menu list it).
- `lua/core/chat.lua`: a `/redo` arm next to `/undo`; like `/undo` it is the reader's and never reaches
the model.
- A second /redo is an answer too: `redo: nothing to redo - the last change is already applied (<path>,
  <where>)` (`nothing_to_undo`, `reason = "already_applied"`), decided by the same measurement as 2.1.

### 2.5 The answer rows put what was restored first (`b910fbd4`)

`undo: restored version <hex12> (<path>, <where>)` - verdict, version, node, then the path. The created
case keeps its word and its sentence; a multi-file change says `undo: restored <n> files` and then one
`version <hex12> (<path>, <where>)` row per file. `/redo`'s rows are the same shape with `redo: applied`.

## 3. Tests

| test | what it pins | base verdict |
| --- | --- | --- |
| `scripts/test-redo-remote.lua` (new, 31 checks) | redo's guard on a peer: a local decoy of the same path is not read; a peer's file that moved refuses `changed_since_undo` and no write crosses; the `/redo` door's answer names version, file and node; a second /redo says `nothing to redo` | FAILS on `4287aae1` (`changed_since_undo` from the local decoy) |
| `scripts/test-undo-command.lua` (+78 lines, 71 checks) | the second /undo is `nothing_to_undo` and says "already put back"; `/redo` re-applies, verifies and answers "already applied" a second time; `/help` lists `/redo`; the peer's change goes back and forth through the same door | FAILS on `4287aae1` (`/help lists /redo`) |
| `scripts/test-undo-pty.mjs` (block read through the card's frame `08ceef88`, 30 checks, **60 columns**) | the real binary in a real pty: `/undo`'s answer at 60 columns still names the version, the node and the file and leads with `undo: restored version`; a second `/undo` answers "nothing to undo ... already put back" and is not a refusal; `/redo` brings the edit back with its version and a second `/redo` says `nothing to redo`; no command reaches the model | the 60-column block read and the `/redo` steps are new |
| `lua/core/canaries/tasks/undo.lua` (the `undo` feature canary) | the loopback canary walks write -> undo -> second undo (answer) -> redo -> second redo (answer) | base answered `version_moved` at `readback` |

The fixture in `test-redo-remote.lua` keeps the peer's copies in a TABLE, not on this disk - a peer's copy
and a local file of the same path must be able to disagree for this bug to be measurable at all - and it
says so in its own header; the seam is `nodes.remote_call` (not a host capability, so not
`scripts/lib/contract-host.lua`). No test touches a live node: no rendezvous, no relay, no
`wa call`, a scratch `WASM_AGENT_HOME` that refuses the real `~/.wasm-agent`.

Wiring: `scripts/test-redo-remote.lua` is a `scripts/test-*.lua`, so the fast path runs it
(`scripts/lib/fast-rows.sh:103` enumerates them) and `wa land` selects it by path; the pty row it belongs
to is `scripts/fast.sh:1063`. Run singly here:

```
scripts/test-redo-remote.lua  -> redo remote ok (31 checks)
scripts/test-undo-command.lua -> undo command ok (71 checks)
scripts/test-changeset.lua    -> changeset ok (40 checks) / changeset integrity ok
scripts/test-diff-route.lua   -> diff route ok
lua/core/canaries/tasks/undo.lua -> CANARY OK (stages: undo, readback, redo)
node scripts/test-undo-pty.mjs (60 columns) -> undo pty: 30 ok, 0 failed
node scripts/test-undo-remote-pty.mjs -> undo remote pty: 15 ok, 0 failed
```

## 4. Texts to approve (verbatim)

Operator/model-facing rows this mission adds or changes:

1. `  undo: restored version <hex12> (<path>, <where>)`
2. `  undo: emptied version <hex12> (<path>, <where>) - that turn created it, so undo restores text and never deletes`
3. `  undo: restored <n> files` (then, per file, `    version <hex12> (<path>, <where>)`)
4. `  undo: nothing to undo - the last change is already put back (<path>, <where>)`
5. `  undo: nothing to undo - the last change is already put back (<n> files)` (then, per file, `    (<path>, <where>)`)
6. `  redo: applied version <hex12> (<path>, <where>)`
7. `  redo: applied <n> files` (then, per file, `    version <hex12> (<path>, <where>)`)
8. `  redo: nothing to redo - the last change is already applied (<path>, <where>)`
9. `  redo: nothing to redo - the last change is already applied (<n> files)` (then, per file, `    (<path>, <where>)`)
10. `  undo: refused (<category>) - <sentence>` / `  redo: refused (<category>) - <sentence>`, then `    <reason>`
11. the `restore_unverified` sentence is now "the file did not hold the expected text after the restore"
    (it was "the previous text": the same check now serves the redo)
12. `/help`: `/redo` - "apply that change again after an undo: here, or on the node that holds the file"

`<where>` is `this node` or `on <node>`; `<hex12>` is the first 12 hex digits of the file's sha256 as the
store records it.

## 5. What this does NOT do

- **No walk-back.** A second /undo answers and does not restore the change before it; that needs a
  per-session cursor the ledger does not have (2.2).
- **No path shortening.** The brief allowed "wrap (or shorten the path in the middle)". Wrapping was
  measured to lose nothing at 60 columns, and shortening would have made the answer's own file name
  shorter than the one the tests (and the reader) can check, so the row keeps the whole path and the
  verdict-first order does the work a narrow window needs. A pathologically long path still wraps over
  several rows, with the version and the node on the first.
- **`/redo` is one command deep.** It re-applies the NEWEST recorded change of this session; there is no
  redo stack either (same cursor problem, 2.2).
- **No new feature-registry row.** `/redo` is part of the `undo` feature (same module, same door shape)
  and the `undo` canary now exercises both directions (`lua/core/canaries/tasks/undo.lua`), so the ONE
  LIST keeps one row instead of two that could disagree.
- `lua/core/tools.lua` is untouched (`git diff 4287aae1 -- lua/core/tools.lua` is empty).
- No release, no fleet update, nothing on a live peer; no factory script was edited, so no diff is
  proposed for the orchestrator.

## 6. Suite run

Narrowed to the rows that name the modules this mission touched (`changeset`, `undo_command`, `chat`,
`commands`, the `undo` canary), under `flock -o ~/Work/missions/.suite.lock`, per the G-wave rule; the
pty rows in `scripts/fast.sh` run with every narrowed run. Result and the exact command:

```
cd /home/victor/Work/missions/undo-polish/wt
flock -o ~/Work/missions/.suite.lock env CARGO_TARGET_DIR=/home/victor/wasm-agent/target/m-undo-polish \
  WA_FAST_ROWS=/tmp/rows-final.txt bash scripts/fast.sh
```

`/tmp/rows-final.txt` is the 32 `scripts/test-*.lua` rows whose text names `changeset`, `undo_command`,
`chat.lua`, `commands.lua` or the `undo` canary, minus the rows `scripts/fast-path.exclude` keeps out.

Result: **158 checks, 2 failed, 0 skipped, 631 s** (log:
`.git/worktrees/wt48/wa-fast-evidence/20261123T222300Z-751412`). Every row this mission touches is
green - `undo-pty` (the 60-column row), `undo-remote-pty`, `undo-command`, `redo-remote`, `changeset`,
`diff-route`, the canaries - and the two reds are **pre-existing on the base**, measured rather than
assumed: both were re-run in a worktree of `4287aae1` (`/tmp/undo-base-uFuX/wt`, a separate worktree, no
`git stash`) against this build's host binary, and both fail there with the same assertion:

```
run block pty: 11 ok, 1 failed   - "the interactive half FAILED - timed out waiting for the run to settle"
tui-chrome pty: 17 ok, 1 failed  - "a click on the icon cell reports Copied N characters, N = the content (no border)"
```

A first narrowed run of the same rows (613 s, 158 checks, 4 failed) also had `esc-stops-pty` red for a
timed check (`826 ms, limit 530 ms at load 4.42`) and my own `undo-pty` red on the one-row read this
mission then fixed - the card's frame (see 1, last paragraph). The `undo-pty` row was re-measured singly
with a scratch root at fast.sh's own depth before the second run, and passed there (30 ok, 0 failed), and
it is green in the second run.

Also run singly: `scripts/test-changeset.lua` (40 checks), `scripts/test-diff-route.lua`, the `undo`
canary task (`CANARY OK`: stages `undo`, `readback`, `redo`), `scripts/test-undo-remote-pty.mjs`
(15 ok, 0 failed) and, for the two pre-existing reds, their base runs above.
