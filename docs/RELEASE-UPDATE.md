# Release awareness: "this node is behind", and what `/update` does about it

A node that cannot tell whether it is current will be current only by its operator's memory. This is
the small, bounded piece that removes that: one request, one comparison, and a banner or a line that
names the release the node is behind.

It is modelled on Pi's version check (read from the installed `@earendil-works/pi-coding-agent`
1.3.0, `dist/utils/version-check.js` and `dist/modes/interactive/interactive-mode.js`), because that
implementation gets four things right that a hand-rolled check usually gets wrong:

| Pi does | here |
| --- | --- |
| one tiny JSON endpoint (`/api/latest-version`) | one GitHub endpoint: `GET /repos/Magaav/wasm-agent/releases?per_page=20`, newest **versioned, non-draft** tag on the node's channel (`stable` skips pre-releases; a node on a pre-release follows pre-releases; `WA_RELEASE_CHANNEL` overrides) |
| compares with `semver` and reports `1.0.0-beta` below `1.0.0` | `release.compare` implements prerelease precedence (numbers numeric, release above its prereleases) |
| checks on start without blocking, and swallows every error | one cached check on start / on load; a failure is silent and the state is `unknown` |
| "already up to date (vX)" when it is | `current` says so; `unknown` never says "up to date" |
| `PI_OFFLINE` / `PI_SKIP_VERSION_CHECK` | `WA_OFFLINE=1` / `WA_SKIP_UPDATE_CHECK=1` (and `WA_RELEASE_FEED=off`) |

## The states

`lua/core/release.lua` answers exactly one question, and `unknown` is a real answer:

| state | when | message |
| --- | --- | --- |
| `behind` | installed tag < published tag | `installed v0.1.0-alpha.11 is behind the latest release v0.2.0` |
| `current` | installed tag >= published tag | `installed v0.2.0 is the latest release` |
| `unknown` | feed unreachable / unparseable, or no recorded release | `cannot tell whether this node is behind: <reason>` |

The reasons are named (`feed_unreachable`, `feed_status_404`, `feed_invalid`, `checks_disabled`,
`not_checked`, `no_recorded_release`, `uncomparable_versions`). A node whose check failed must not
read as "up to date" - that is the silent success this module exists to prevent.

## The commit banner: `Update available (<short sha>) — /update here, or wa update in a terminal`

`lua/core/update_banner.lua` answers the question `wa update` can actually answer, in the **two
channels the updater has**. It compares the **installed commit** (`installed.txt` `commit=`, plus
`binary_source=` and `binary_release=` when the binary came from a published release):

- **tree** (`runtime-worktree.txt` names a checkout): the candidate is the tree's local `origin/main`,
  because `wa update` fetches it and deploys a build of it. No release feed is read and no request is
  made on this path. A dirty tree is refused by `update.lua`, so it draws nothing either.
- **release** (no runtime tree): the candidate is the newest `node-<sha12>` release in the feed that
  carries **this machine's** three assets - `node-<sha>.manifest`, `wa-<triple>-<sha>` and
  `wa-sentinel-<triple>-<sha>` (`x86_64-unknown-linux-gnu` or `aarch64-unknown-linux-gnu`;
  `WA_NODE_TARGET` overrides). A newer aarch64-only release is skipped, not advertised to x86_64.

| state | when | what is drawn |
| --- | --- | --- |
| `behind` | tree: local `origin/main` descends from the installed commit. release: the newest installable release is newer, by ancestry or by the published window | `Update available (<candidate sha12>) — /update here, or wa update in a terminal` on the CLI's **session-status-content** line (yellow, directly above the session status bar), once at session start, and on the window's own **session-status-content** line (same yellow, directly above the composer footer, one line, ellipsised) plus a topbar badge - never an overlay |
| `current` | installed == the candidate | nothing; an existing badge and line are cleared on the next load |
| `ahead` | local git proves the installed commit descends from the candidate | nothing - a tree ahead of `origin/main`, or an install newer than the feed, is not told to update |
| `unknown` | no recorded commit, no feed, a dirty tree, or no release with an asset for this machine (`no_installable_asset`) | nothing (the reason is in the cache and the JSON; `wa update` still explains its own refusal) |

The check **never fetches and never merges**. Local git answers one question only (`merge-base
--is-ancestor`, on objects already on disk); on the release channel the feed is the only network fact.

Caching: `<state>/update-check.json` (`host.paths().config`, i.e. `~/.wasm-agent`) holds the published
**window** - tag, commit and asset names, never the verdict - and when it was last asked for. The
verdict is recomputed on every read from that window and the *current* install record, so the
indicator disappears the moment the node runs the new commit, without waiting for a request. The
window is claimed (written) before the request, so fifteen minutes is at most one call even across a
failure, a crash or three processes; a failed refresh keeps the last good window, so a known update
survives transient outages. `POST /update {"check": true}` returns `banner` (cache only - a page load
never costs a request). The served node refreshes the cache on its quiet housekeeping tick
(`wa_sync_tick`, which only runs in a real node); the CLI asks at session start. A bus fact
`kernel.update.available` is published per completed refresh when the host exposes a bus to Lua
(today it does not - docs/BUS.md - so the cache is the whole surface).

**Stability.** The verdict depends only on the install record, the tree's `origin/main` and the cached
window - never on how many times it is asked, nor on the fifteen-minute window rolling over with an
unchanged feed. The window's earlier rendering put the same sentence in a floating toast **and** on the
standing line, and hid both under `body.ui-resting` whenever the pointer rested (`ui/style.css`), which
is the appear/disappear the operator reported. The toast is gone and the standing line is never hidden
by UI rest: one answer, one row, until the answer changes. `scripts/test-update-banner.lua` pins the
same line across repeated reads and across window rollovers; `tests/update-banner.js` pins the same row
across repeated draws and with `ui-resting` toggled.

**`/update` typed in the composer.** The shell submits the form on Enter; an exact command name now
dispatches even when the slash menu was never opened (`ui/app.js`'s `exactCommand`). Before that, an
`/update` typed without the menu highlighted was sent to the model as a message: `work`'s sentinel box
was empty and nothing was installed, so the reader saw no effect and no reason.

Knobs: `WA_UPDATE_CHECK=off`, the existing `WA_OFFLINE=1` / `WA_SKIP_UPDATE_CHECK=1`, a feed override
`WA_UPDATE_CHECK_FEED=<url>|off`, `WA_UPDATE_CHECK_FIXTURE=<file>` (no network), `WA_UPDATE_CHECK_CACHE=<file>`
and `WA_UPDATE_CHECK_TRANSPORT=gh|curl|http` (default: `host.http`, then `gh`, then `curl`) and `WA_UPDATE_CHECK_PER_PAGE=<n>` (the published window, default 5).

## session-status-content: the line the notice lives on (07/11)

One line directly **above** the session status bar is reserved for transient session notices, in
both surfaces. It exists because the notice used to be drawn *inside* the status bar's own row: on
the CLI footer it competed with the session numbers and pushed them right, and on the window it had
no row at all. Now:

- **empty takes no line.** With nothing to show the row returns to the chat (the output region ends
  on the status row's edge) and the window removes the element - there is never a blank gap.
- **the sentence is unchanged**, and yellow (`cli_view`'s `warning` role, #ffc107; the stylesheet's
  `--warn` in the window), one row, clipped with an ellipsis and never wrapped at any width.
- **a rebuild replaces it.** While `build-status.json` says `building`, the `⟳ building wasm-agent ...`
  loader is that line (with the progress bar in the Rust renderer) and the notice disappears; a
  finished build shows `✓ wasm-agent rebuilt ...` for a moment, a failed one shows
  `✗ wasm-agent build failed ...` for `FAILED_FOR` (60s) and then the notice is back - a failed build
  leaves the update available, so the notice is never the thing that is lost. `BUILDING_FOR` (120s),
  `INSTALLED_FOR` (30s) and `FAILED_FOR` are `lua/core/update_banner.lua`'s and
  `rust/wa-term/src/build_status.rs`'s, and the tests pin them against each other.

The precedence is `update_banner.session_content({notice, build, now})` - one function, so the CLI
cannot disagree with itself. The renderers are three, and the tests pin all three: the Lua view's
framed screen (`lua/core/cli_view.lua` `session_draw`, `region_bottom`; plain text in a captured
transcript), the native editor's row (`wa_term::terminal_editor::Editor::session_row`,
`session_content` - the editor owns the row whenever it owns the screen, because it also reserves it
out of the output region), and the window's footer (`ui/app.js` `paintSessionNotice`, above
`.composer-footer`).

One integration point is still pending and is the host's, not a renderer's: the native editor draws
the **loader** today (from `build-status.json`) but has no source for the *notice* text, so the CLI
draws that one itself through the host's `{S}` status-row token. Wiring it exactly is one call from
`rust/wa-capabilities/src/host.rs` next to `editor_footer` (`editor.session_notice = text` plus the
`layout_frame` redraw `refresh_build` already does); until then the line is correct, the region is
reserved by this module rather than by the editor, and the transcript may repaint it until the next
frame.

## Refreshing an open TUI after a deploy

From the session running in that terminal, call `await tools.tui_refresh()` instead of asking the
reader to run `wa --resume`. The tool reports `queued: true`, not a completed restart. Once the
turn finishes and the editor is idle (no draft, panel, queued input or selection), the CLI reopens
the same session with the installed build, just like `/restart`. Repeated requests coalesce.

The request lives only in that editor and cannot target a different session. A headless turn gets
`tui_not_attached`. The tool neither deploys nor restarts the node.

## `updating…`: the row while the update is happening (07/11)

The session-status-content row has a second sentence now, and it is the one the reader needs at the moment
the update actually happens: **`updating…`**. It is drawn in the same yellow, on the same row, one line above
the status bar, and it REPLACES the standing notice while it is up - a page (or a terminal) that keeps saying
"a new release is published" during the install is telling the reader the wrong fact.

- **the CLI** (`lua/core/cli_restart.lua`'s `M.UPDATING`/`M.line`, composed in `lua/core/chat.lua`) says it
  while a restart is due and has not happened yet: the binary under this process was replaced (or a restart
  was asked for), the run in flight has to end first, and the reader can see what the wait is for. It is
  cleared when the restart turns out not to happen (the loop guard's refusal, a failed exec) - a line that
  claimed `updating…` under a restart that is not coming would be worse than no line. On the successful path
  the re-exec replaces the process, and the new one starts with an empty row: that is the "then clears".
- **the window** (`ui/app.js`'s `paintUpdating`) says it while its node does not answer and an install was
  in progress (`/health`'s `upgrading` record), and clears it on the one recovery edge
  (`clearNodeRestartStatus`), where the offline claim and the install bar are cleared too - never later,
  never on a timer of its own.
- **the precedence** is `pending restart` > `updating…` > the standing notice > the build loader/result.
  One row, so one resolver on each surface: the CLI composes it in `chat.lua` (delegating the notice's own
  half to `update_banner.session_content`), the window in `paintSessionContent`.
- **it is not a claim about the end state.** Nothing says "updated": the sentence describes the gap, and the
  evidence that it closed is the transcript that comes back on the same row (`restoreSession`) or the CLI
  drawing the same session again via `wa chat --resume`.

Tests: `scripts/test-seamless.lua` (the sentence, the three states of `M.line`, the view drawing it on row
19 of a 21-row framed screen in the warning yellow and giving the row back when it clears, and the wiring on
both surfaces), `tests/seamless-reconnect.js` (the window's row against a stub DOM: `updating…` while the
node is away during an install, cleared and the standing notice restored when it answers), and
`docs/SENTINEL.md`'s delegation section for the kernel half of the same update.

## The installed side: `release=` in `installed.txt`

The comparison is on tags, so the install has to name one. `scripts/deploy.sh` writes
`release=<tag>` when the commit it installed is exactly a tag (`git describe --tags --exact-match`);
`/update` goes through that deploy, so the ordinary path stamps every node from now on.

An install from before this change carries a commit and no tag, and answers `unknown`
(`no_recorded_release`) until its next deploy. That is deliberate: resolving a tag back to a commit
would cost a second and third request, and a guess is worse than a named gap. `scripts/upgrade.sh`
still writes an interim record with no tag - the deploy owns the final record.

## Where it surfaces

- **CLI**, on start: one line, only when actually behind. The commit banner prints
  `Update available (<latest sha12>) — /update here, or wa update in a terminal` and puts the same sentence on the
  session-status-content line above the status bar (see above); when the commit feed cannot decide,
  the tag line above is the fallback -
  `update available: installed v0.1.0-alpha.11 is behind the latest release v0.2.0 - /update installs it`.
  Silent for `current`, `ahead` and `unknown`, and never inside the transcript.
- **CLI**, `/update`: the deploy verdict, then `release: ...` when behind.
- **Window**, on load: a topbar badge and the same sentence on the session-status-content line
  directly above the composer footer, in yellow, for as long as the node is behind - drawn once after
  the first paint from `POST /update {"check": true}` (`banner`). Not a transcript row, and not an
  overlay: the line takes its own row under the text area (a toast pinned to the window's bottom edge
  covered the text area and its divider - operator, 10/11, removed).
- **Window**, `/update`: the same sentence in its notice.

`POST /update {"check": true}` is **read-only**: it never synchronizes the tree, never takes a backup
and never writes a sentinel request. A window reload cannot install anything. `fresh: true` bypasses
the tag cache; the commit banner in the same answer is always cache-only.

## The pre-update backup, and a store that is being written

`/update` takes a checked snapshot of every SQLite store before it queues a deploy, because the new
binary migrates the schema and an older one refuses a migrated database. On 07/11 that backup refused
three updates on two nodes with

```
backup_failed: .../graph.db.d/graph.db: database disk image is malformed
```

while the same file passed `PRAGMA quick_check` immediately afterwards and the second `wa update`
succeeded. The store was being written by the graph component while the copy was read, and the torn
read was treated as corruption. The backup now separates the two questions (`lua/core/backup.lua`):

- **A store that is being written is retried, not refused.** Every store is read through SQLite
  itself (`VACUUM INTO` through the interpreter's connection - never a byte copy, so committed WAL
  pages are included) under a busy timeout of 15 s, and a read that comes back `busy`, `locked` or
  `database disk image is malformed` is retried up to 3 times with 250 ms and 500 ms of backoff.
- **A store that is damaged still refuses.** Before every retry the *source* is asked
  `PRAGMA quick_check`, twice: two readings that call the image broken mean damage, and the update is
  refused immediately with SQLite's own verdict - exactly the message above, from a store that is
  really malformed.
- **Every copy is checked before it is reported.** The copy must pass `PRAGMA integrity_check`; a copy
  that fails is never counted as a snapshot, so a torn copy cannot become the recovery source it was
  meant to replace.

The whole snapshot is still per store, not one simultaneous multi-store point in time, and a refused
backup deploys nothing (`backup_failed` in the verdict, `nothing was queued`).

### The graph store is copied by its owner's lock (`host.graph_snapshot`, 13/11)

The retry above treats a symptom, and on 13/11 the symptom was still there: `graph.db` was corrupting
again on `wa-desktop` - 77 quarantine copies in `graph.db.d/` on node `work`, 30 on `openclaw`, and
`wa update` refusing with the same `backup_failed` line. The graph component writes its store from
inside WASI, where SQLite has no POSIX byte-range locks and the journal mode is `delete`, not WAL
whatever `wa_sqlite::tune` asks for; in `delete` mode a commit is a page overwrite that excludes
nobody, and this backup's native connection read the file mid-commit. Measured on `wa-desktop`: 3,653
`database disk image is malformed` reads and torn copies in 70 s of concurrent index + backup, on a
store that passed `PRAGMA integrity_check` immediately afterwards. The store was never damaged - the
reading side lost a race - so each false verdict moved a sound store aside and rebuilt it.

So a graph store is no longer attached at all. `lua/core/backup.lua` asks `host.graph_snapshot`, and
`rust/wa-capabilities/src/graph.rs` takes the same cross-process lock (`.<db>.lock`) that every graph
component call holds for the whole guest run before it reads, through SQLite's online backup API with
one `PRAGMA integrity_check` on the copy (`rust/wa-snapshot`). The guest only exists inside such a
call, so the read cannot meet a page mid-commit.

- **A store that cannot be copied right now is skipped, with one named line.** `backup_skipped:
  <store>: <reason> (derived: the code graph is rebuilt from its sources, so this backup steps over
  it)`. The reason is the capability's own - `graph_store_busy` when an index held the lock past
  `wait_ms`, `graph_store_damaged` when the store really answers like a broken image, and
  `graph_snapshot_failed` for anything else. A derived store never refuses a deploy; the ledger and
  every store that cannot be rebuilt keep the rule above, because a damaged ledger is exactly what a
  rollback needs.
- **The verdict names the skip.** `verdict.backup_skipped` lists `{source, reason}` and
  `backup_skipped_message` says how many derived stores were stepped over; `backup_failed` is not set.
- **One quarantine copy per store, not one per detection.** `quarantine_database` removes the copy it
  is about to replace (its own store's siblings only, by name) before it renames the malformed store
  aside, and logs one line with the reason. `scripts/reclaim-disk.mjs` still reclaims a directory an
  older binary filled, keeping its newest copy, and `wa clean` prints the bytes it freed per category.

Knobs, all optional: `WA_BACKUP_ATTEMPTS` (3), `WA_BACKUP_BACKOFF_MS` (250). The busy timeout is not a
backup knob any more: `lua/core/sqlite_busy.lua` owns "how patient are we with a busy database"
(`WASM_AGENT_SQLITE_RETRY_MS`), and `WA_BACKUP_BUSY_TIMEOUT_MS` was its second answer (ARCHITECTURE.md laws 17-19).

`rust/wa-snapshot` is the same rule as a library, using SQLite's online
backup API step by step, for the host path once a store is copied outside the Lua interpreter; its
fifty-snapshot writer test (`cargo test -p wa-snapshot`) is where real concurrency is exercised, since
one Lua interpreter has one SQLite connection and cannot lock a store against itself.

Tests: `scripts/test-backup-live.lua` (real stores, a WAL store whose rows exist only in the `-wal`, a
damaged store refused, the retry/backoff/damage classification driven through a stub host) and
`scripts/test-backup-locks.lua` (lock files are never copied).

## Caching, and the one risk

A check is cached for ten minutes in `<config>/release-cache.json`, so a reload is not a request. The
cache is re-validated on the way out: a hand-edited or half-written file answers `unknown` rather than
a version nobody published.

The risk this names: the check runs on the interpreter thread, and this repository has already
measured what a network call in a request path costs (`lua/core/model_window.lua` blocked `/models`
for 4.7 MB and the node looked wedged while `/health` kept answering). The mitigation is the cache
plus a route that is only asked on load and on `/update` - **not** a `/version` poll, which runs every
second. If a future editor moves this onto a hot route, that measurement is the reason not to.

## One command, both kinds of node

`/update` (chat and window) and `wa update` / `wa --update` (shell) are the same request:

- **tree install** (`runtime-worktree.txt` names a checkout): fast-forward the tree to `origin/main`, then
  queue a Sentinel deploy, which builds, proves on a scratch port, installs and restarts once idle;
- **release install** (`installed.txt` says `via=linux-bootstrap`, no tree): if the bundle brought its
  updater - `<install>/scripts/install.sh`, the same one-command front door that installed the node,
  verified with the bundle's own `files.sha256` - run THAT: `--check` first (read-only), then `--update` in
  a transient `systemd-run --user` unit, because it stops `wa-sentinel.service` and must not be a child of
  the processes it replaces (`docs/INSTALL.md`, "the updater is a neighbour of the binary"). An install
  from before the bundled updater has none, so for it the old path below is still the answer - refresh the
  bootstrap clone, run `scripts/linux/bootstrap.sh --check` (which bundle, verified, current or not), then
  run the bootstrap for real in the same kind of transient unit. A bundle published before 12/11 carries
  no updater and the front door says `updater=absent` rather than fetching a file called `install.sh`
  from an older ref, where that name held an SSH client wrapper.

`wa update --check` is read-only: a tree install fetches origin and compares the installed commit
with `origin/main`; a release install runs the bootstrap's verified `--check`. It writes no request
and installs nothing.

### `wa update` follows the install it asked for (24/11)

MEASURED on `work`, 24/11: `wa update` printed nothing while the deploy compiled 48 of 456 crates after
three and a half minutes, and 361 s into a build that died it printed nothing at all. So the command now
follows its own request to the end (`lua/core/update_follow.lua`):

- the **first line** names the target and what the INSTALLER will do, and never more than that. A
  release list that names this exact commit gives `install: published binary for <sha12> on <triple> —
  download, no build`; otherwise it is ONE line, `no published binary is named for <sha12> here: the
  installer looks for one built from the same inputs, and builds from source only if there is none
  (minutes)` - because `scripts/deploy.sh` searches for a release built from the same compiled inputs
  (`wa_node_release_digest_search`), and that finds a covering release for every scripts/Lua-only
  landing. The words `building from source` are printed only when the installer itself says so
  (`deploy: no published binary for this commit; building this tree`);
- every change of phase prints one line with the elapsed time. A real build shows its bar and names the
  source - `building 48/456 compiling wa-host (from source, on this machine) · 3m30s`; a published
  install has no bar to draw and says `installing the published binary (no build) · 1m10s`. A waiting
  install says what it waits for. Nothing is repeated while it does not change; a heartbeat every 30 s
  shows the clock, so a cold build is never drawn as a dead one;
- the final line names what happened: `installed <sha12> · 5m12s` and exit 0, or `failed: <reason> ·
  <elapsed>`, then **the installer's own last lines** (up to eight of them, from `deploy.out` for this
  request), then a `next:` line saying what this node still runs and where that output is - and exit 1.
  Nobody needs to open a file to read why;
- a request the sentinel never starts is not followed forever: past the installer's own idle bound
  (`WA_DEPLOY_IDLE_BOUND`, 1800 s; `WA_UPDATE_FOLLOW_BOUND` overrides it, 0 waits forever) the line is
  `stopped following after <elapsed>: the sentinel has not started this request (...); wa update
  --follow picks it up again`, and the command exits 1. Nothing is cancelled: the request stays in the
  box and the next `wa update --follow` reads it;
- `--detach` writes the request and returns at once, naming the one command that re-attaches
  (`wa update --follow`); `--follow` attaches to the newest deploy this node still has in flight and
  asks for nothing. Ctrl-C stops following, not the install: the installer is a separate process the
  sentinel spawned detached.

Nothing here is a new protocol: the follower reads the files a deploy already writes (`deploy-result.json`,
`build-status.json`, the sentinel's `queue/` and `failed|done/` records, `deploy-state.json`,
`deploy-pending.json`, `deploy.out`) and matches the installer's verdict by **request id**, so the
previous deploy's result is never read as this one's. `wa update <node>` follows the peer's own
`status` instead (`docs/REMOTE-UPDATE.md`).

### Answering "is this published?" - `wa update --check`

`wa update --check` is the one place a person ASKS, so it **refreshes the release list first** (24/11):

    release list: 5 entries, read just now, newest node-<sha12>
    this node (<sha12>): ...
    behind by (<sha12>): ...

The refresh is bounded (`M.REFRESH_SECONDS`, 10 s). A refresh that fails is said out loud and the old
list's own date is shown instead - never silently skipped, never read as "this is current":

    release list: 5 entries, read 2026-11-21 01:42Z, newest node-e4e40405d89b; the refresh just now
                  failed (feed_unreachable), so this is the list as it stood

And the per-commit answer names the release the **installer** would take, not just the exact tag. "no
published binary for <sha>" was true by name and false in effect: `scripts/deploy.sh` then looks for a
release built from the same compiled inputs (`wa_node_release_digest_search`) and downloads that one. The
same library call runs here (`M.covering`), bounded, and its answer is printed:

    no binary is published under <sha12>'s own name; the installer downloads node-<sha12>, built from the
    same inputs

When the lookup cannot run - no tree, no target, or a node told to stay offline (`WA_OFFLINE=1`,
`WA_UPDATE_CHECK=0`) - the sentence says what the installer will still do at install time:

    no binary is published under <sha12>'s own name; the installer also accepts one built from the same
    inputs and looks for it at install time

A commit the list does not name is **not** called unpublished: its answer keeps "the release list cannot
say whether ...", and adds the covering release when the lookup found one. The list's own date travels with
the answer, and `wa update --check` can now take up to ~20 s (10 s for the list, 10 s for the lookup).

## An update installs the whole component set, and enables none of it

A deploy carries two things that update separately from the core: the Lua tree, and the pinned WASI
components in `components.lock`. Since 08/11 the second one is **every** production component, not
`graph` alone (`docs/COMPONENTS.md`, `docs/FEATURES.md`): a node that was told to run a component had
nothing to run, because the component was never installed.

What `/update` (and `wa update`, and a deploy) does with them, in order:

1. the set is the names `components.lock` pins - read from the lock, never from a list in `deploy.sh`;
2. every name is resolved (already installed, this node's cache, the release bundle
   `components-<sha12 of the lock>`) and verified against the pin (sha256 **and** bytes) before anything
   is written;
3. the set that is installed now is recorded (`<components>/.prev/components.set`), each component's
   previous triple is kept, and the new set is installed - module and manifest first, pin last;
4. a refusal anywhere in the set puts the whole previous set back and the deploy stops with nothing
   half-installed (`component_install_failed`, `component_hash_mismatch`, `component_size_mismatch`).

**The lock's sha is the release identity**, so changing one pin - a new component, a rebuilt one - asks
for a different bundle: `scripts/publish-components.sh` builds and verifies the assets for the current
lock and prints the `gh release create` command. Until that release exists a node with a wasm toolchain
can still deploy (a local build needs `WA_DEPLOY_COMPONENT_REPIN=1`), and a node without one refuses by
name instead of half-installing.

The factory's Linux channel checks the released commit's component set before uploading, including
when resuming an existing tag or finishing a deferred signature. Reusing an already-indexed channel
also rechecks the components without uploading. The publisher downloads the matching lock and its
assets; a missing descriptor or a WASM hash or size mismatch stops publication. After upload, every
archive and both signed-checksum files must read back with the exact name and byte count before the
publisher writes the index. A failed readback does not undo the upload.

**Installing is not enabling.** The new components are inert until `policy.json` says otherwise
(`features`), and `wa features` answers which of them this node actually routes to - installed sha,
enabled, source, active path and reason. A rollback restores the previous component set along with the
previous Lua tree, so "the node we were running an hour ago" includes its components.

## Ring 1 of the torus: the binary decision is content-addressed, and every record says where its minutes went

[TORUS.md](TORUS.md) is the topology (nothing is the core; every segment is replaced by a neighbour) and
its ring 1 is the update path. Two pieces of that ring landed with this section, and both replace an
answer that was true only for whoever was watching.

**Does this commit need a new binary?** The deploy answered it by classifying every path that changed
since the installed commit, which needs the installed commit to be an ancestor of this tree and re-derives
the same question the release manifest already answers. It is now `wa_node_binary_reuse`
(`scripts/lib/node-binaries.sh`), and it answers content-addressed first: `installed.txt` records
`binary_inputs=<sha256 of the commit's compiled inputs>` (written by `record_installed`), and a commit
whose compiled inputs hash to that digest keeps the installed binary **without** a diff, without ancestry,
and without fetching a build of it. Only a record that carries no digest (an install from before this
change) falls back to the path classification, and says so in its own line. The reuse path is the reason a
Lua-only release transfers no binary: `scripts/test-update-ring.sh` reads that path out of `deploy.sh` by
its own markers and fails if a resolver, a download or a verification appears in it, and the same test
fails if the *binary* path stops resolving a release (so it cannot be passed by deleting the download
step).

**Where did the deploy's minutes go?** `wa_phase` already printed `deploy: [phase] compiling 32.8s` as it
went; the number existed only in the stdout of whoever watched. The same measurement is now kept in
`WA_PHASE_TRACE` and written into `deploy-result.json` as `phases: [{"name":…,"ms":…}]`, and the copy the
sentinel keeps at `sentinel/deploy-protocol/<id>/result.json` is the same bytes. `[]` means no phase had
finished when the record was written (a refusal before the first phase), never "no data" - a reader can
tell the two apart. `wa update --all` (below) is the first reader of that field.

**`wa update --all` is a table, and it installs nothing.** `lua/core/update_all.lua` prints one row per
node this node can see: `node · where · installed · candidate · state · detail`, the local row first. The
local state is the verdict this node's own tree proves (`update.check`); a peer's is `current` (the same
commit), `differs`, or `unknown` with the reason (offline, a refusal, no installed commit named) - never
`behind`, because this node does not hold that node's history, and the row says exactly that
(`peer_history_unavailable`). The peer half is one signed read per node (`remote_update.inspect`, the
peer's own `check`, which writes nothing). `wa update <node>` is still the call that installs, one node at
a time, under that node's own Sentinel.

Tests: `bash scripts/test-update-ring.sh` (26 checks, gate) and
`WASM_AGENT_LUA_ROOT=$PWD WA_SCRIPT=scripts/test-update-all.lua wa --db <scratch>/t.db` (43 checks, fast
path). Full deploy behaviour is unchanged except where these two decisions are read: the candidate is still
proved on a scratch port under a throwaway identity, the install is still `upgrade.sh`'s backup plus one
rename, and a refusal still installs nothing.

## What this does not do

- **Channels are two, and inferred.** `stable` follows releases; a node that runs a pre-release follows
pre-releases (every Linux/desktop version published so far is an alpha, so skipping them made every node
answer `unknown`). `WA_RELEASE_CHANNEL=stable|prerelease` overrides. Android bundles are published as releases of
their own (`wa-android-<commit>`, see `releases/index.json`), so they are filtered out by exactly that
rule - `/releases/latest` would have handed a desktop node a commit name and the check would have
answered `unknown` forever.
- **It is not a security boundary.** The feed is GitHub over HTTPS and its body is only rendered as
  text; nothing is installed from it, so a forged body can annoy a reader but cannot place a byte.

## Tests

`scripts/test-release.lua` - 68 checks, no network: precedence (`alpha.12` below `0.1.0`, numeric
prerelease identifiers, build metadata ignored), the published body, every verdict, the installed
record, the cache hit/miss/stale/corrupt cases, offline and a missing fixture.

`scripts/test-update-banner.lua` - 174 checks, no network: the `node-<sha12>` tag parser, the commit
prefix rules, the identity a build and a prebuilt record produce, the release-list filter (version
tags, Android bundles and drafts skipped, no note text carried), every compare outcome
(older/equal/newer/unknown), the exact banner line, the fifteen-minute window (hit at `CACHE_MS - 1`,
request at `CACHE_MS`), the claim that makes a failed request cost one call not one per tick, offline
with and without a cache, the banner clearing when the installed record names the release and
returning when it does not, the bus fact's shape (no message text), the served-node memo, and the
default paths. The last third is **session-status-content**: the `building`/`installed`/`failed`
precedence and the notice coming back, the freshness windows pinned against
`rust/wa-term/src/build_status.rs` and the notice's yellow pinned to `#ffc107` on both sides, the
build-status file reader (a fixture, a broken file, a missing one) - and the view itself, driven with
its screen set: no notice takes no row, the notice is drawn yellow on the row above the status bar
while the bar keeps its own content, a build replaces it on the same row, a failure hands it back,
and 40 columns is 40 columns with an ellipsis. `tests/update-banner.js` - 64 checks in the gate's
`js:` set: reads the real `ui/app.js` functions and runs them against a stub DOM (line + badge
drawn, nothing floats over the text area, badge acts, current clears both), the session-status-content line
above `.composer-footer` in the stylesheet's yellow, removed when there is nothing to say and
ellipsised rather than wrapped, and pins the one sentence across `lua/core/update_banner.lua`,
`app.js` and the CLI. `rust/wa-term`: `cargo test -p wa-term` covers the same layout rule on the
native editor's side (`session_row`, `session_content`, 55 tests). Run them the way the gate does:

```sh
WASM_AGENT_LUA_ROOT=$PWD WASM_AGENT_HOME=$(mktemp -d) WA_SCRIPT=scripts/test-release.lua wa --db "$WASM_AGENT_HOME/t.db"
WASM_AGENT_LUA_ROOT=$PWD WASM_AGENT_HOME=$(mktemp -d) WA_SCRIPT=scripts/test-update-banner.lua wa --db "$WASM_AGENT_HOME/t.db"
node tests/update-banner.js
(cd rust && cargo test -p wa-term)
```
