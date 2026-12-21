# The Lua ↔ Rust host boundary

The Lua core decides what the agent does; `host.*` is everything it needs from
the platform. Those functions are the seam that becomes WIT imports when the Lua
core runs as a WASM component, so their semantics have to be boring and exact.

## Search dependency

At startup the host ensures `rg` works: reuse a working copy on PATH, otherwise
download checksum-pinned ripgrep into `host.paths().config .. '/bin'` and prepend
that directory to the process PATH inherited by shell tools and workers. No admin
rights or Pi installation are needed. Windows and Linux/macOS x64/ARM64 have
release assets. Initial provisioning needs network access and PowerShell on Windows
or `tar` on Unix; a cached copy works offline. If provisioning fails, startup reports
`ripgrep_unavailable` and exits instead of leaving the model to discover shell 127.

## Missing values: `nil`, never "no values"

A host function **always returns a value**. An absent one is `nil`.

This is not pedantry. A Lua function returning *zero* values expands to nothing
when used as an argument:

```lua
tonumber(host.getenv("NOT_SET"))   -- if getenv returned 0 values:
tonumber()                         -- -> error: bad argument #1 (value expected)
```

That is exactly how `host.getenv` broke every turn on Windows until it pushed an
explicit `nil`. The same trap applies to any new accessor: return `nil`, return
an empty string, return `0` — but never return nothing where a caller could
reasonably expect one value.

Lua code should still be written to survive a missing capability (an older host,
a WASI shim that has not wired something up):

```lua
local ok, value = pcall(host.some_thing)
if not ok or value == nil then ... end
```

## Paths: ask, do not assume

Use `host.paths()` — never `$HOME`, `/tmp`, `/proc` or a drive letter:

| field | meaning | Linux | Windows |
| --- | --- | --- | --- |
| `home` | user's home | `/home/ubuntu` | `C:\Users\Victor` |
| `config` | per-user config | `~/.wasm-agent` | `C:\Users\Victor\.wasm-agent` |
| `data` | persistent state | `~/.wasm-agent` | same |
| `cache` | throwaway | `~/.wasm-agent/cache` | same |
| `temp` | scratch | `/tmp` | `%TEMP%` |

`lua/core/paths.lua` wraps it and degrades to the environment if the host is too
old to answer, so callers use `paths.config()` and never build strings.

Why this matters, learned the hard way:

- Windows does not set `HOME` at all, and Git Bash sets it to `/c/Users/...` —
  a POSIX path a native binary cannot open. The config file was silently
  ignored and the agent ran with "no model configured".
- `host.uuid()` read `/proc/sys/kernel/random/uuid` and fell back to the process
  id, which is one value per process, so the second write in any session failed
  with `UNIQUE constraint failed: turns.id`.

The rule that follows: **no Linux-only path may appear in the Lua core or in
Rust code that Lua depends on.** Rust may use `std::env::temp_dir()` and friends;
it must not hardcode `/proc`, `/tmp` or `/var`.

## Environment

`host.getenv(name)` checks what the host resolved (the config file, the home
directory, the database path) and then the real process environment.

Do not use `os.getenv` in the Lua core. On Windows, Rust's `set_var` is invisible
to the C runtime's `getenv` — the UCRT caches the environment at startup — so
`os.getenv` returns what the process was launched with, not what the host
resolved. That silently disabled the entire configuration file.

## The clock

The clock is the **node's own OS clock**, not UTC. `platform.local_clock()` (and the shared
`time` tool the model calls) returns `local_iso` with a numeric offset, `utc_offset_minutes`,
the zone name and the UTC instant; the environment line the model reads names that offset, so
it never has to guess the zone. Human-readable log lines (`on-stale.log`, `deploy.log`, the
upgrade poll line) are stamped in local time **with the numeric offset**, because an operator
reading them is comparing them with their own OS clock. Machine values that are compared or
protocol-bound (`installed.txt`'s `at=`, `deploy-result.json`) stay UTC so a string comparison
does not depend on the machine's zone.

## Redaction

`host.log(message)` masks credential-shaped text before printing, and the Lua
side has `lua/core/redact.lua` applied at every boundary that leaves the process:
provider errors, server replies, the REPL printer, and text persisted into the
trace. Errors are stored redacted, not only displayed redacted, because the trace
is readable later from the session view.

The mask keeps the last four characters (`sk-...7f2a`) so an operator can still
tell *which* key failed without being able to use it.

## Supervised execution and automation

`host.exec(command, cwd, timeout_seconds?, launch_context_json?)` is the synchronous facade for an owned
**operation**; the optional third argument bounds it (1-86400 seconds, the configured
default when omitted). `host.exec_timeout(timeout_seconds?)` reports the same effective
foreground deadline for the configured default or a requested override, including a tighter
remaining child-run budget; out-of-range integer overrides return `nil`. `host.operation`
exposes explicit launch receipts, status, cursor-based output, bounded waits and
cancellation; `host.jobs` manages automation definitions/enable state, never executes
a job itself. Both always return one JSON value, including failure. The optional
fourth exec argument and operation-start `_launch_cwd` are internal trusted Lua
adapter context (`requested`, `source`, `required`), not model-schema authority.
Dispatch rebuilds that context from the original request and current binding;
model arguments cannot supply a weaker required flag. Required launch directories
refuse before admission/spawn if unavailable; legacy direct host callers retain
the missing-directory fallback. Do not add a
second shell runner with `Command::output`, `read_to_end` or detached reader threads.
See [OPERATIONS.md](OPERATIONS.md) and [JOBS.md](JOBS.md) for contracts, platform
limits, authority, recovery and the regression tests.

### Exec output is bounded, and the clipping is visible

A `host.exec` result carries a **bounded view** of each stream, not the whole stream: the first
8 KiB and the last 16 KiB with an explicit elision-marker line between them once the middle is
dropped. The budget is unchanged (24 KiB per stream); only the split is new, and the beginning is
kept so a first-line parse no longer loses its answer. `output_truncated` says the view dropped
bytes; `stdout_truncated`, `stderr_truncated`, `stdout_elided_bytes` and `stderr_elided_bytes` say
which stream and how much; the complete stream is on disk at `stdout_path`/`stderr_path`.

Two rules follow. A caller that needs the *beginning* of unbounded output must ask a bounded
command for it - `git rev-parse --path-format=absolute --git-common-dir`, `git log -1`,
`git branch --show-current` - rather than parse the first line of a listing that cannot fit (this
is what refused a healthy repository over a 26 KB `git worktree list` twice in one day). And a
guard whose input was clipped, or whose required value is missing because it was clipped, must
refuse with `output_truncated_requires_bounded_command` - never with a message that blames the
repository for the host's bookkeeping. `lua/core/command_output.lua` and
`lua/core/git_repository.lua` are the shared helpers for both rules.
## Bounded image reads

`host.read_file(path)` answers the file's text, or `nil` **and a named reason**:
`read_file_missing:<path>`, `read_file_unreadable:<error>`, `read_file_is_a_directory:<path>`,
`read_file_too_large:<bytes>><limit>` (limit `WASM_AGENT_READ_FILE_MAX_BYTES`, default 8 MiB) and
`read_file_not_text:<bytes>`. Before 10/11 every one of those was a bare nil, so a reader could not
tell an 8 MB file from a missing one; `file_tools.lua`'s `read` carries the name to the model.
`host.read_image_base64(path,max_bytes)` first
sniffs PNG, JPEG, WebP and GIF magic bytes, then reads at most the caller's explicit
bound and returns a JSON envelope with MIME, byte count and base64. `not_image` tells Lua
to continue through the text reader; missing, unsupported and oversized inputs are
separate visible errors. MIME is never trusted from the extension.

The base64 exists only to cross the Lua/WIT seam. Lua stores the image through the
content-addressed attachment path, removes its private reference from the textual tool
result, and materialises bytes only while constructing a provider request. The `read`
tool therefore stays one operation for text and images without putting base64 into the
ledger.

## Portable file search

`host.grep(pattern,path,options_json)` performs literal substring matching; Lua
validates options before dispatch. It returns matches, scan counts, explicit skip
categories and completeness, never silently substitutes shell grep/findstr semantics.
Case sensitivity, bounded result/depth controls and exact extension filters are
supported. Per-line clipping is marked; directories are sorted, symlinks skipped,
file reads bounded to 4 MiB and traversal bounded to 20,000 entries. These are scan
limits, not a hard filesystem deadline. See [TOKEN_EFFICIENCY.md](TOKEN_EFFICIENCY.md)
for read paging, single-file batch-edit limits and local deterministic index caching.

## The client bridge: three states, one budget

The desktop window is not a host function: the window dials *out* to the node and
long-polls for commands, so the node needs no inbound path to the user's machine.

That channel has one contract, and the reason each clause exists is a failure:

- **A connection cannot cost another connection anything.** The accept loop used
  to serve one connection at a time: a peer that opened a socket and said nothing
  blocked every later poll, `mark_poll` never ran, and the only symptom was
  `client_not_connected` — which blamed the window, which was healthy. Requests
  are now read on their own thread with a read timeout.
- **Three states, not one flag.** `bridge.health` (does the node's bridge answer
  its own probe: `ok` / `degraded` / `wedged`), `connected` + `last_seen_secs`
  (is the window polling), and `busy` (what it is doing right now) have three
  different remedies. `/health` carries the same block as `client`, and the
  `nodes` tool shows it as the `client` row, so the answer costs no round trip.
- **The window is never the remedy.** The error text for a wedged bridge says so
  explicitly: restarting the window is not a fix, and a second window would split
  one bridge's commands between two pollers.
- **The caller's patience travels with the command.** `host.client(action, args,
  timeout_ms)` sends `budget_ms`; the client bounds its own work by it (a launch,
  a shell command) so a `client_timeout` means the work *stopped* rather than that
  the caller stopped waiting. The result is kept by id, so
  `client {action:'result', id=...}` collects an outcome even if the window has
  gone in the meantime.
- **A poll carries state.** Every poll posts what the client is and what it last
  did (no probes), which is what makes the awareness above free.

Browser control (`client {action:'browser'|'cdp'}`) lives in
`rust/wa-window/src/cdp.rs`, where a port is never assumed: an endpoint must
prove it is DevTools, the profile's own `DevToolsActivePort` is the authority for
which port Chrome chose, and a launch that hands off to an already-open profile is
reported as itself instead of as a 35-second timeout. The fluent `browser.open`
checks the final URL against the requested URL and fails explicitly on redirects;
a loaded homepage is not proof that a requested share page opened.

## The database capability

Each interpreter owns its **own** SQLite connection to the node's one WAL
database. Only the plugin runtime and the client bridge are shared. A shared
connection made a transaction one interpreter held open visible to every other
interpreter, and let a rollback there erase a peer's committed row. The
connection lives inside the interpreter's owned `Host`, so it closes (and rolls
back any open transaction) exactly when the interpreter does.

`host.sql_exec`/`host.sql_query` return a statement error as `{error=...}`; they
**never force a rollback**. SQLite permits the caller to recover inside its
transaction, and a forced rollback would silently end it - a Lua caller that
caught the error and wrote again would then autocommit that later write and break
atomicity. A transaction is closed only when:

- the caller runs `ROLLBACK` (or `COMMIT`) itself, or `memory.in_transaction`
  rolls back a failed `fn`;
- a Lua callback error is uncaught at the serve boundary, which calls
  `Lua::rollback_if_open()`; or
- the interpreter's connection drops with the VM, rolling back whatever it held.

### The rows, as a table or as text

`host.sql_rows(sql, params_json)` answers the same rows as `host.sql_query` from the same reader
(`read_cells` in `rust/wa-capabilities/src/host.rs`), so the two cannot drift: same statement, same
authorizer, same values, and only the shape they cross the ABI in differs. The typed answer is a Lua
table of rows, column name to value:

- a SQLite INTEGER arrives as a Lua integer and a REAL as a float - the number *type* is part of the
  contract, because `5` and `5.0` compare equal but concatenate differently - and a NON-FINITE REAL
  (SQLite can hold +-Inf) arrives as NULL, which is what the JSON path's `null` decodes to;
- TEXT as a string, and a BLOB as the `<N bytes>` placeholder `sql_query` has always answered
  (never the bytes themselves);
- NULL as an ABSENT key, which is exactly what decoding a JSON `null` into a table gives today;
- a failure as `nil, error` - never `{error}`, because a table carrying an `error` key would itself
  be a row, and a caller that forgot to check it would read the failure as data.

Why it exists: the turn loop reads its own transcript with `SELECT *`, and on avell 47 KB of JSON cost
2.6 ms of pure-Lua decoding per read - 80% of the whole call
(`docs/missions/reports/seam-audit.md`, row 9). The record shape is `wa:kernel/sql`'s `value` variant
(`wit/kernel/sql.wit`); this is that shape on the native ABI, where the alternative is text plus a
decoder. `lua/core/memory.lua`'s `query()` takes it when the host has it and keeps the JSON path
otherwise, so a node whose binary predates the capability is unaffected; `scripts/test-sql-rows.lua`
proves the two agree, value by value and type by type, on a seeded ledger and on the turn loop's own
read.

### Contention: one policy, and a name when it cannot be had

Measured 2026-11-12, the failure this section exists to remove: on `work` an interactive run ended at
18:14:58 with `lua/core/memory.lua:1056: database is locked` while `wa serve` handled relayed calls; a
relay proof against `wasm_the_first` lost 2 of 10 parallel `status` calls while one long call ran (0 of
10 without it); serve.log carried `[placement] lua/core/completions.lua:28: database is locked`. Since
the relay fix up to three admitted calls run at once, each in its own interpreter with its own
connection to the one WAL database, so contention is the ordinary case - and a call or a run that fails
of it is a defect.

`rust/wa-sqlite` owns the policy. Every store - the ledger, the graph, jobs, the operation index, the
resource claims, the subagent journal, the run journal, the rendezvous registry, the component pool -
opens through it and gets the same `PRAGMA busy_timeout`, WAL, `synchronous=FULL` and foreign keys. A
read-only connection gets the wait and not the journal mode: a reader cannot change it, and asking it to
on a store that is not yet WAL fails the read.

| knob | default | what it bounds |
| --- | --- | --- |
| `WASM_AGENT_SQLITE_BUSY_MS` | 5000 | one statement's wait inside SQLite |
| `WASM_AGENT_SQLITE_RETRY_MS` | 20000 | all attempts of one statement/transaction together |
| `WASM_AGENT_SQLITE_RETRY_ATTEMPTS` | 5 | how many attempts one unit may make |
| `WASM_AGENT_SQLITE_SLOW_MS` | 0 (off) | report one statement slower than this on stderr, to find a long holder |

What is retried, and the rule that makes it safe:

- **A statement, never a unit.** `host.sql_exec`/`host.sql_query` retry `SQLITE_BUSY`/`SQLITE_LOCKED`
  with jittered bounded backoff. A refused statement applied nothing, so re-running *that statement*
  cannot double-apply an effect. A Lua closure is never re-run here: it may already have done work
  outside the database.
- **The exception SQLite creates is detected, not retried.** `SQLITE_BUSY_SNAPSHOT` (a write conflict
  inside a transaction) *rolls the transaction back*; retrying the statement then would commit alone
  what the caller meant as one unit. `is_autocommit` before/after catches it, and the answer says to
  retry the unit.
- **A transaction retries its BEGIN and its COMMIT, never its body** (`lua/core/sqlite_busy.lua`,
  `memory.in_transaction`). A `BEGIN IMMEDIATE` that failed took no lock; a `COMMIT` that returned busy
  has not committed and the transaction is still open, so repeating `COMMIT` is what SQLite asks for
  (`no transaction is active` afterwards means an earlier attempt landed). The body is repeated only
  where the unit says it is safe: `memory.append_turn` is, because everything it does - the message
  row, the search row, the session touch, the journal row - is inside that one transaction.
- **A retry nested inside a retry inherits the outer deadline**, so two budgets cannot multiply into a
  minute of waiting.
- **A lock that cannot be had ends with a name:** `database_busy: <what> could not get the lock within
  <n>ms (<k> attempt(s), last: <sqlite's sentence>) (retryable)`. Callers match the name; the placement
  tick defers on it instead of failing the call (`lua/core/subagents.lua`); a run's failure carries it
  instead of SQLite's sentence from three frames down.

Writes are kept short so that waiting is never the answer: every transaction in the tree is database
work only - no model call, no `host.exec`, no HTTP - so a hold is milliseconds and the retry rides it
out. `scripts/test-sqlite-busy.lua` proves the four claims: the policy in one process, an append
landing through a held lock, a lock held past the deadline ending as `database_busy` (and not as a dead
process), and six processes - a `serve` lane, three relay lanes, two CLI readers - with zero
`database is locked` failures.

Migrations are process-wide and run **once**: `host.db_ready()` reports whether
the schema has been migrated, and `host.mark_db_ready()` records that it has.
Both return exactly one value (`nil` for the marker);
`scripts/test-host-contract.lua` pins that arity. A second interpreter booting
while another holds a write transaction therefore does not replay the DDL and
block on the lock. `:memory:` uses a shared-cache URI so every interpreter sees
one database rather than a silent per-interpreter split.

## The code graph

**Status: DORMANT - OFF by default on every node from G (23/11, `docs/GRAPH.md`).** While the switch is off
(the `graph` row of the feature resolver: `"features": { "graph": true }` in `policy.json`, or
`WA_GRAPH_COMPONENT=1`) every capability below answers `graph_dormant` with `effect: none` and names the
switch, the `graph` tool is not in the catalogue, and no store, worker or watch exists. The rest of this
section describes them as they behave when the graph is switched on.

`host.graph_index|query|search|source|overview|impact|explain|path|caps|stats|status` expose `wa-graph`'s SQLite
index of the source tree to Lua. **Since stream C (05/11) the graph is the `graph` WASI component**
(`rust/components/graph`, wasm32-wasip2, built by `scripts/build-components.sh graph`, needs
wasi-sdk): tree-sitter, SQLite and every query run inside it; `wa` no longer links tree-sitter or
`wa-graph`. The host side (`rust/wa-capabilities/src/graph.rs`) only resolves root/db, mounts the root
read-only at `/graph/root` and a private database directory read-write at `/graph/db` (the
`dirs` grant, docs/COMPONENTS.md), serializes calls per database (a mutex plus a file lock for
other processes) and schedules background refreshes from edit hints and the OS watcher. Each call
admits content itself (capture → compare → index changes as revision committed+1), so hints only
make answers cheaper, never more correct. The kernel's lock file is `.<db>.lock`, and the dot
matters: SQLite inside the guest locks through `<db>.lock` beside the database (its dot-file
style), so a kernel lock at that name made every write answer `database is locked` for the whole
busy timeout. Two further rules come from the same seam: the database's own files (the database,
its journal and both locks) are never counted as edits - when `db` names a path inside the indexed
root every index run writes them into the watched tree - and a `<db>.lock` found while the kernel
lock is held has no owner (a component run killed mid-transaction leaves one), so it is removed
instead of blocking every later write. A cold build of a real tree is minutes, not seconds
(1,533 files ≈ 51 s native, ≈ 578 s through the component: docs/KERNEL.md "C1 results"), so an
index run gets a 600 s budget while a read keeps the caller's `wait_ms` (60 s by default) and may
answer "use read/grep" while the background build finishes. A node without the component installed answers every
graph verb with `graph_component_unavailable: component_not_installed:graph`, which is why a deploy
installs the component as part of the same install: `components.lock` pins `graph.wasm` by sha256
and size, `scripts/deploy.sh` stage 3e proves the candidate binary answers through it, and
`scripts/lib/deploy-components.sh` swaps it in with the previous triple kept for the rollback. A node
without a wasm toolchain needs no manual step: the deploy installs the pinned bytes from the
`components-<short sha of components.lock>` release (built once by
`scripts/publish-components.sh`), verifies them against the lock, and caches them under
`<install>/components-cache/<lock sha>`, so a repeated deploy does not refetch. The configured
runtime graph lives beside the ledger, in its own directory (`<home>/.wasm-agent/graph.db.d/graph.db`;
the pre-component `graph.db` is no longer read and is rebuilt once on first use). Model source actions pass the session
worktree (or explicit `cwd`) as `root`; Git audit/impact normalize it to the Git
top-level for both patch and index. Failed/missing required bindings refuse.
Unbound navigation uses the configured runtime root. Other canonical roots get
on-demand caches at `<configured-db-stem>.roots/<root-SHA256>.db.d/graph.db`, leaving the
runtime watcher/index independent. Explicit host `db` overrides are preserved.
`WA_GRAPH_ROOT` and `WA_GRAPH_DB` override runtime defaults;
`WA_GRAPH_WATCH=0` disables its watcher. See [GRAPH.md](GRAPH.md).

Reads pin a read-only database snapshot and compare every in-scope file's exact
bytes before and after answering. A stale or unbuilt graph is rebuilt
synchronously, or returns an explicit error; it cannot appear as an empty answer.
That refresh may take the write lock. `host.graph_index` is also a write path and
is incremental by content hash, so a repeat with nothing changed reparses nothing.
A whole index run is one `BEGIN IMMEDIATE` transaction, so a reader sees the old
graph or the new one - never a half-indexed file - and the watcher and a manual
index cannot interleave.

Every verb returns a JSON string, and an error as `{"error": ...}` — the same
shape as `host.sql_query`. On a node whose host predates the capability the
globals are absent; `lua/core/graph.lua` tolerates that and reports
`graph_unavailable`, and the `graph` tool checks for it before calling.

`graph_search(text, opts)` ranks source definitions and returns selectors plus
visible lexical confidence evidence. `graph_source(opts)` accepts one of those
`path/name/line/kind` selectors and returns an exact, bounded source page from
the verified snapshot; `next_byte_offset` continues a large definition. It
cannot select a path absent from the graph snapshot.

`graph_status(opts)` reports `ready` as the component's own verdict: the committed snapshot holds
every indexed file's current bytes, compared byte for byte. It is not "no refresh is queued" - a
queued warm-up cannot make an answer stale because every call admits content first, and a status
that raced the background worker reported a fresh graph as unready. `queued`/`active`/`dirty_hint`
report the warm-up separately, and `failure` reports a background build that failed.

`graph_snapshot({db, copy, wait_ms})` takes one consistent copy of a graph store for the pre-update
backup, under the same cross-process lock (`.<db>.lock`) every component call holds for the whole guest
run. It is not a general database copy: the component writes its store from inside WASI, where SQLite
has no POSIX locks, so a reader that does not hold that lock can meet a page mid-commit and answer
`database disk image is malformed` about a store that is sound (measured 13/11: 3,653 such reads in 70 s
against a live index). `wait_ms` (default 15000) bounds the wait for a running index; past it the answer
is `graph_store_busy`, and a damaged store answers `graph_store_damaged`. The copy is written beside
itself and renamed only after `PRAGMA integrity_check`, so a failed attempt leaves nothing that looks
like a snapshot. See `docs/RELEASE-UPDATE.md`, "The graph store is copied by its owner's lock".

`graph_overview(opts)` returns bounded architectural orientation: languages,
modules, entry points, routes, capabilities, dependency hotspots, boundaries,
and edge-resolution coverage. Every section reports exact `total`, `returned`,
and `truncated` counts. `graph_impact(request)` maps a native or Git changeset to
changed symbols, then follows resolved dependency edges inbound, outbound, or
both. It returns factual reachability with call-site evidence and resolver
provenance; it does not assign a risk score. Impact pages use a cursor bound to
the graph generation and request so a continuation cannot silently cross a
source change.

The watcher is a `notify` watcher in the kernel's graph scheduler (one thread, which calls the
component's `index` tool); `serve` registers the runtime root at startup, other roots register on
first use. It registers before indexing once on
startup (off the accept path, so a large tree never delays the port) and reindexes
on change, debounced so one save's burst is one parse. Watcher errors are logged;
query-time verification is the correctness backstop. This verifies a source
snapshot, not the version already loaded into a running Lua worker.

A failed background build is not retried at once. The delay grows per consecutive failure (2 s,
4 s, 8 s ... capped at 300 s) and the streak stops after 8 failures, so a broken root costs a
bounded amount of CPU instead of one attempt per edit event; `index_attempts`, `retry_in_ms` and
`retry_exhausted` report that state, and one failing streak prints one line, not one per attempt.
Only a new error text prints another. An explicit `graph_index` resumes a stopped streak. A
failure whose text says the database is corrupt (`database disk image is malformed`, `file is not
a database`) is derived-state damage: the database and SQLite's siblings are renamed to
`graph.db.malformed-<UTC stamp>` under the same cross-process lock the calls take - moved aside,
never deleted - and the rebuild is queued at once. Three consecutive quarantines stop the loop and
leave the files for an operator, because a disk that keeps producing a malformed database is not a
scheduling problem.

## Drawing while Lua is blocked

`host.ticker(spec_json)` is the one capability that draws, and it exists for a single
structural reason: the CLI keeps a status line on screen for as long as a run is in
flight, and the interpreter spends most of that time blocked inside `host.http_stream`,
so nothing on the Lua side can repaint it. A run that is thinking and a run that is hung
looked identical - a frozen frame and a clock that had stopped.

The host runs a timer thread and draws the same line the view would have drawn. The line
stays Lua's: `spec.line` is that line with exactly two tokens left in it, `{m}` (one of
`spec.marks`, a JSON array, cycled per tick) and `{t}` (the seconds since `spec.started`).
The indent, the words, the separators and the round counter are the caller's text, so the
animated line and the printed line cannot drift apart.

- One ticker per process, drawn on that process's own stdout. The view only starts it when
  its output *is* stdout, so a captured transcript never has a second writer.
- `spec.row` (1-based from the top of the window) is the row to draw on, for a view that keeps a
  frame: output in a scroll region, a status row, and the reader's input row below it. The ticker
  places the cursor there for each frame and hands it back (save, `CUP(row,1)`, the line, restore),
  which is what lets it draw while the terminal's cursor stays on the row the reader types on. A
  frame with no row would put the status line on exactly that row. Without `row` the line is drawn
  at the cursor and, because the reader may be typing at the cursor, a line that needs more room
  than the last one commits the row instead of taking their columns.
- **The row it draws on is the reader's row.** A run is exactly when a reader types, the terminal
  echoes at the cursor, and the cursor sits at the end of this line. So a frame rewrites only the
  columns it drew (a shorter line is padded with spaces, never `\27[2K`, which would erase the
  message they are halfway through typing), commits the row with a newline when it needs more room
  rather than writing over columns that may now hold their text, and saves and restores the cursor
  (CSI `s` / `u`) around the write. `cli_view.status_draw` obeys the same rule on the Lua side,
  because the view writes this line too. A terminal that ignores cursor save/restore garbles the
  *display* of a line typed during a run and loses nothing: the line is read from the reader thread,
  never from the screen.
- Stopping is immediate - the thread waits on a condition variable, not on a sleep - and the
  caller stops it before writing anything else: two writers on one line is how a line
  becomes two half-lines.
- The clock's shape (`59.9s`, `1m00s`, `2m05s`) is the twin of `cli_view.duration`, because
  the elapsed time of a call that has not finished cannot be computed by the side that is
  blocked. Both sides pin those three values in their own tests, so a one-sided change fails
  a test rather than a frame on a screen.
- `WASM_AGENT_CLI_TICKER=off` disables the motion for a caller that wants the sequences
  without it.

`scripts/test-cli-ticker.lua` measures the timer for real: it starts a ticker, then sleeps -
so it cannot repaint anything itself - and the gate reads the frames and the clock out of
its captured stdout.

The raw editor uses three rows above a footer on the last viewport row. The footer
shows per-run rounds/tools, live elapsed time, tokens, cache hits and context usage;
the last summary stays there while idle. `spec.width` bounds the animated line after
clock substitution, so a growing clock cannot wrap it. Resizing a Windows ConPTY
resets its scroll margins: the ticker reclaims the output region and redraws the
draft at the new size even while Lua is blocked. The view refreshes its dimensions
before subsequent output. All native writes finish at the draft's explicit cursor,
because a saved Windows cursor may move with scrolling output.

Risk: this retains a custom VT editor rather than replacing the CLI architecture.
Unknown key sequences are ignored; terminals smaller than seven rows cannot host
the framed editor's **box**.

A short console has a FRAME, though (Fable, 03/12): below the box's floor (`EDITOR_MIN_ROWS`,
`rust/wa-capabilities`; the view's `screen_rows` says the same) the node lays the frame out for the rows
the console HAS - the session status bar owning the last row at the console's width
(`wa-term::terminal_editor`'s `footer_frame`, drawn at every height), and the transcript (the pinned
request on its first row) above it. What gives way there, named rather than left to be discovered: the
input box, the run's own status line (the host's ticker asks `status_line_has_a_row` and writes nothing),
the session-status-content line and the self-wake row. Before this the frame was `nil` under the floor and
the view kept drawing the frame of the window it had before the shrink: measured idle on this node with no
key sent, a 60x3 window had its status bar rewritten at row 40 and column 77 every two seconds, and the
terminal wrapped the model onto the row under it. `WASM_AGENT_CLI_FRAME=off` / `WASM_AGENT_CLI_EDITOR=off` retain the
existing fallback. The real-terminal fixture is `scripts/test-cli-terminal.lua`;
its input assertions and rendered-frame observations complement parser unit tests.
Orca on Windows sends `ESC CR` for Shift+Enter, so that sequence (also Alt+Enter)
inserts a newline rather than being discarded; plain CR still submits.

## Input that arrives while Lua is blocked

`host.input_start()`, `host.input_take(timeout_ms)` and `host.input_stop()` are the ticker's
mirror image. The status line exists because the interpreter cannot repaint while it is blocked;
this exists because the interpreter cannot *read* while it is blocked. `wa chat` used to call
`io.read("*l")` between turns, so while a run was in flight nothing read stdin at all: a reader
typing their next message typed into a stream nobody was looking at, and the line was lost. pi and
codex do not lock input, and a reader compared them to this, correctly.

So a thread of the host reads stdin for the life of the process, and Lua takes what arrived when
it next runs. In `wa chat`, complete non-command lines are now taken before the next model
round and appended as durable user turns, so they steer the current run after its in-flight
model/tool call finishes. Slash commands and everything after one remain queued for the REPL;
if the model has already produced its final answer, the line becomes the next turn. This is
round-boundary steering, not per-keystroke interruption.

- `input_start()` starts it, once per process; a second call is still `true` and does not add a
  second reader - two readers would split the reader's typing between two queues and neither
  caller would see the whole of it.
- `input_take(timeout_ms)` waits up to that long for at least one line and answers
  `{lines, now, eof, running}`. `now` is a parallel array of booleans, index for index with
  `lines`: true where the reader sent that line with Ctrl+Enter (or the fallback chord) - see
  "A line typed during a run: queued or now" above. A binary older than that chord answers no
  `now` array, and every line it hands over is a queued line. **`lines` is an array and never a missing value**: "nothing typed yet"
  is not "no console", and a caller that cannot tell the two apart stops on a keystroke that has
  simply not happened yet. `timeout_ms` of 0 is "take what is there now".
- `input_stop()` asks the thread to stop and does **not** join it: it is blocked in a read that no
  portable call can interrupt, and making the process exit wait for the reader to type one more
  line is a worse answer than one thread dying with the process.
- `terminal_run(command, cwd)` is the CLI's `!` mode: the reader's own command runs in the FOREGROUND of
  the console's terminal, the way a shell runs it, so a password prompt (sudo, ssh, a git credential) is asked
  and answered there. The reader thread parks, every other screen write is held, the chat's screen is left for
  the alternate screen in the terminal's own (cooked) mode, and the command is made the terminal's foreground
  process group with the terminal as its stdin; its stdout and stderr are shown as they arrive and kept
  (bounded) for the transcript. When it exits, raw mode, the reports and the chat's screen come back and the
  chat is redrawn from its state. It answers `nil` without a live console, and the caller uses `exec`. Every
  supervised operation (`exec`, the `bash` tool) leads a session of its own with NO controlling terminal: a
  prompt there fails at once (`sudo: a terminal is required ...`) instead of being stopped by SIGTTIN/SIGTTOU in
  a background group of the chat's tty, which froze the chat until the exec timeout (14/12).
- On a real console with a live frame, `input_start(1)` switches stdin into raw mode and
  returns `editor:true`. The host reader edits and redraws a three-row input area while Lua
  is blocked; `input_editor(row,width,height)` places it after the view sets its scroll region.
  The input area is a rounded box with a status line above and a footer below
  (`editor_footer(text, model)`, the model right-aligned); the status row exists only while a run
  is in flight (`editor_status(on)`); typing `/` opens the slash menu under the box from the list given to
  `input_commands(json)` (arrows move, Tab completes, Enter runs, Esc closes). `panel(spec)`
  opens a Claude Code-style panel over the bottom of the screen - a list, a text or `secret`
  field, or a timed wait - and blocks until the reader answers or presses Esc; `panel()` closes
  it. A secret field draws bullets only and its text goes only to the caller, never to history.
  The chat itself is a transcript the host draws (`transcript_block(topic, code)`,
  `transcript_write(text)`): topics (thinking, tool calls) fold to three rows; Ctrl+Up from the
  draft focuses them, Up/Down move, Right/Left expand/fold, Esc returns to the draft.
  A **code-mode block** (`code = true`) is the exception: it is drawn expanded while it is the newest
  one - so a running script streams - and collapses to ONE row when the next one starts
  (`transcript_fold(summary)`, built by `lua/core/codemode_block.lua`); Ctrl+O pins a block expanded
  so a newer one cannot collapse it, and the same key lets it go. `transcript_rewrite(offset, text)`
  replaces a committed row counted from the block's end, which is how a running inner call's `⏳` row
  becomes `✓` in place (docs/CODEMODE-VIEW.md).
  `transcript_live(text)` writes the row a *running* tool call owns, inside that call's own block
  under its heading, replaced in place as its facts change (`""` takes it away);
  `transcript_head(text)` rewrites the current block's first line, which is how a heading printed
  when the call started gets its outcome dot when the result lands.
  `transcript_adopt(said, rows)` is the turn taking the reader's line that Enter already drew
  (console-stream phase 2): the input side wrote it as a provisional request block in the frame the
  keystroke ended with, and `cli_view.accepted` hands its own rows here - when `said` is that line they
  replace the provisional ones in place and the answer is true (nothing else is written); otherwise the
  provisional rows are taken away and the answer is false, and the caller writes its rows as before.
  `wake_changed()` hints that committed wake state changed. It sends no data.
  `run_journal_arm(session)` arms an optional Linux input wake before reading. Its JSON status is
  `snapshot`, `changed`, `wakes_changed`, `idle` or `fallback`. Empty session drops it. No journal payload crosses the wake.
  `run_journal_runs(session)` and `run_journal_events(session, run_id, after, limit[, drawn])` read the
  node's run journal (`<db>.run-journal.sqlite`) read-only, one read transaction per call, so a console draws a
  turn the NODE runs for its session while it runs (console-stream end state 7, `lua/core/run_follow.lua`). The
  first answers `{runs, node}`: the session's queued/running runs and those changed in the last two minutes, and
  `node` = `alive` | `gone` | `unknown` from the stamp the node leaves in the journal (`journal_owner`), so a run
  left `running` by a dead node is let go at once. The second answers one page of a run's events after a cursor
  for that session's own run only (`run_journal_not_this_session` otherwise); with `drawn` (first sight) it
  starts after the run's last checkpoint at or below that ledger seq and says where (`start_seq`).
  A nonzero continuation cursor absent from that run is `run_journal_stale_cursor`; the console
  ends the follow as unknown rather than rewinding and duplicating the answer.
  `transcript_card(ranges)` marks the DIFF BODY of a card in the NEXT write - `[{from, to}]`, inclusive
  line offsets of that write. The block is then a card: one blank row above and below it, never folded
  to three rows, drawn open up to `CARD_ROWS` (40) lines per range with ONE row counting what it hid
  (`… +N lines (ctrl+o to expand)`), and a press on that row or Ctrl+O on the newest card draws every
  line. The frame, the heading (`● Create(path)`) and the counts are never folded, and every line is
  written either way - the bound is display over a block the transcript already holds
  (lua/core/diff_view.lua, rust/wa-term/src/transcript.rs).
  `transcript_copy(markers)` marks lines of the NEXT write as copyable - `[{at, text}]`, the line of
  that write and the text a click on its copy icon puts on the clipboard (OSC 52): a fenced block in
  the chat copies itself, and a press anywhere but the icon is still a selection (#114).
  `transcript_hold(on)` keeps writes undrawn until it is released, then draws once (a resumed
  session's replay); while the chat follows the bottom only the rows on screen are wrapped.
  `status_snapshot(spec)` stores the `/status` panel; `/status` submitted while a run is in
  flight is shown from it by the input thread at once (Esc/Left/Enter close it) instead of
  being queued behind the run.
  `editor_children(json, error, focus)` is the in-window record of THIS session's delegation: one row
  per agent it spawned, between the self-wake fact and the session-status-content row, `<child id> | <state>
  | <last commentary>` - at most three slots, the third of them the `...` affordance row once there are more,
  and Up/Down move the window only while the strip holds the keys (`focus`). `json` is the session read's
  `children` block (`lua/core/memory.lua` `children_of`), and `error` is what that read answered with
  INSTEAD when it failed: it keeps a row of its own, so "this session spawned nothing" and "the node could
  not tell" are never the same picture. A commentary never wraps and never grows the row - it slides right to
  left inside the cells that are left, one cell per tick, on the same tick the status row is drawn on.
  `editor_wakes(text)` is the self-wake fact (`⏰ 2 wakes · next 14:05`) on a row of its own, directly
  `editor_notice(text)` is the update notice on the editor's own row between the input box and the session status bar ("" takes the row away). The editor is its ONE drawer: the Lua view hands it the text and paints nothing there (14/11, a second writer covered the box's bottom border).
  above the session status bar, or "" to give the row back when no wake is scheduled: it used to be
  appended to the status bar's own line, where it squeezed the numbers.
  `local_view(command, spec)` is the same channel for a whole balloon: a read-only command publishes
  its pages (`{title, lines, options = {{label, hint, view|pop|run}}}`, `captured_at`) at a turn's
  start and at every model round, and the input thread draws them when the command is submitted
  mid-run. Enter opens a page, Esc or Back returns, Esc at the list closes, and an option with `run`
  queues that line for the interpreter's next turn - the client never changes state itself.
  The balloon every command draws in is `lua/core/balloon.lua`; `panel` is its renderer.
  The view addresses the rows the menu and panels move by token (`{O}` output, `{S}` status);
  the host fills them in under its input lock.
  Enter clears the draft immediately and queues a complete line without terminal echo or a
  newline on the bottom row. Ctrl+J/Shift+Enter inserts a newline; arrows, Home/End,
  Backspace/Delete, history, Ctrl+A/E/K/U/W, bracketed paste and UTF-8 are handled locally.
  Ctrl+Z undoes the last draft edit and Ctrl+Y (or Ctrl+Shift+Z where the terminal reports it)
  redoes it, cursor included: typing is one step per word, a paste is one step, and each delete,
  kill, completion or history recall is its own (raw mode clears `ISIG`, so Ctrl+Z is a key here,
  not SIGTSTP). **Ctrl+V reads the system clipboard once** and pastes what is on it: an image type
  listed becomes `[Image #n]`, and otherwise the clipboard's text goes into the draft at the cursor as
  a bracketed paste puts it - its newlines stay lines, it replaces the selection, and the whole paste
  is one undo step - with a path to an image in that text attached exactly as a dropped path is. The
  tool is `wl-paste` on Wayland and `xclip` on X11, `WA_CLIPBOARD=off` stops the reading, and the
  footer says what was there when nothing can be pasted: `the clipboard is empty`, or the types this
  node cannot paste, named. A line sent while a run is in flight is listed above the status line
  (`↪ Steering queued · next safe boundary: …`, the web UI's words) until Lua takes it, and lines
  Lua takes but holds for after the run (a slash command) stay listed through `input_held(json)`.
  `terminal_write` serializes view, local slash-command output and ticker output with the
  editor's frames. `input_stop()`
  restores terminal input mode and codepage, and the CLI host also restores them on Lua errors.
- Pipes, redirected stdout, tiny/dumb consoles and `WASM_AGENT_CLI_EDITOR=off` retain canonical
  line input. Raw mode is never enabled for a captured transcript.
- `lua/core/cli_input.lua` is the Lua side, and tolerates the capability being absent (an older
  binary) by falling back to the blocking read it replaced.

## A line typed during a run: queued or now

While a run is in flight the reader can still type, and the difference between the two ways to send
that line is the whole of "talk to wa while it works" (Victor, 21/11, copying Claude Code):

* **Enter is QUEUED.** The line is delivered at the next context boundary and it ends nothing: the
  script that is running finishes exactly as if nothing had been typed, every call it planned is
  executed, and the line becomes the model's next input right after the script returns.
* **Ctrl+Enter is NOW.** The host raises the run's own interrupt (the flag `host.run_cancelled`
  answers, the same one Ctrl+C uses) and queues the line: the script's wait ends at its next
  one-second slice, calls already in flight keep running and stay resumable as pending handles,
  effects not yet admitted are refused, and the reader's line is the model's next input.
* **The fallback chord is Ctrl+G.** Most terminals send the same CR for Ctrl+Enter and Enter, so
  where the terminal cannot tell them apart (or does not speak the kitty keyboard protocol, which
  reports Ctrl+Enter as CSI 13;5u) Ctrl+G is the same send-now act. xterm's CSI 27;5;13~ is bound
  too.
* The distinction is made in the editor (`rust/wa-term/src/keymap.rs`, the Sending rows) and
  recorded per line by the reader thread, so the queue holds the kind beside the text and
  `lua/core/cli_input.lua` hands it on (`METHODS:now_lines()`). It is never inferred from what
  the line says.
* Between runs both keys are the same thing: a send-now line at an idle prompt is an ordinary
  Enter, and the interrupt is raised only while a run is in flight, so it can never cancel a run
  that has not started.
* **A slash command with a menu or a page opens NOW, mid-run.** A line that is only "/prompt text"
  waits because only the interpreter can turn it into a turn; a `/reasoning`, a `/sessions` or a
  `/nodes` does NOT, because the client draws its page from a published snapshot
  (`host.local_view`, `lua/core/local_views.lua`) while the interpreter is inside the model call.
  What waits is the command's EFFECT, declared on its row in `lua/core/commands.lua`: `"now"` (a
  view, a copy, a session switch - the default), `"next_request"` (the pick is recorded at once and
  the next request carries it; `/reasoning`, `/thinking`, `/model`, whose running turn keeps the
  level it was pinned to) or `"after_turn"` (one named reason per command: `/update`, `/undo`,
  `/new`, `/approve`...). A pick from a mid-run page arrives as the line the page queued
  (`/reasoning high`), and `chat.lua`'s mid-turn door applies it at the next round boundary; Esc,
  or the value already in force, queues nothing.

Risk/limits: the editor uses a three-row viewport; long drafts remain intact but older
rows scroll out of that viewport. Ctrl+C never discards the draft: during a run it interrupts
the turn, idle with a draft it only shows a hint, and on an empty draft a second press within a
second quits; Ctrl+D on an empty draft ends input. A terminal resize during a blocked
run is applied to the frame on the next prompt, not on the next keystroke. Complex emoji
ZWJ/grapheme widths are approximate. `WASM_AGENT_CLI_EDITOR=off` disables raw mode and
`WASM_AGENT_CLI_FRAME=off` disables the pinned frame if a terminal needs canonical input.

`scripts/test-cli-input.lua` is observed through a real child process, like the ticker's test and
for the same reason: the reader is a thread, so the only honest evidence is that process's own
behaviour. Its producer on stdin writes the second line **while the script is asleep**, which is
the one arrangement that distinguishes a reader thread from a read in the REPL: with `io.read`
that line would have arrived to nobody.

## The CLI owns the mouse, bash mode, and restarting itself

The fullscreen transcript on the alternate screen - its keys, its folds, the wheel, the scrollbar and
how it is given back - is `docs/TERMINAL.md` (`rust/wa-term/src/scroll/`). The inline console below is
unchanged and stays the fallback (`--inline`, a pipe, `WA_TUI=inline`).

The chat is painted by this process into a scroll region (`crate::transcript`), so the terminal's own
scrollback never holds it and its native selection only ever covered what was on screen. The editor
therefore turns on SGR mouse reports (`?1002h ?1003h ?1006h`, off again with the paste mode in
`input_stop`): a drag over the chat area selects (reverse video, the view frozen while it lasts),
**a click on the scrollbar's column jumps there and a drag on its thumb scrolls** (the thumb is thick
while the pointer is on it, which is what `1003` - any motion - is for), and
**Ctrl+C with a selection copies it** through OSC 52 - the terminal's clipboard, also over ssh and
`docker exec`. Without a selection Ctrl+C is unchanged (interrupt; twice to quit). The wheel moves
the chat **one row per mouse report** - a notch of the wheel is the several reports the terminal sends
for it (foot multiplies them by its `[scrollback] multiplier`) - and PageUp/PageDown keep their third
of it. Shift+drag still makes the terminal's own selection where the terminal honours it (foot,
xterm). The pure part - decoding reports, slicing cells, the copied text - is `src/selection.rs`.

Type or paste `!` at the start of a draft, even before existing text, to enter bash mode. The prompt
and dividers turn pink. Pasting does not run the command. Esc leaves bash mode; Backspace or Ctrl+C
also leave it when the draft is empty. Enter shows **!** followed by a space and the command, and submits
`!<command>`. `lua/core/bash_mode.lua` hands it the terminal (`host.exec` when no terminal is
available). The transcript shows the output under the command, keeping its columns, without a
second tool heading. For more than 40 lines, click the count or use Ctrl+O to expand. The native
transcript keeps the first and last 2,000 lines of each oversized stream and marks the omitted middle.
Separately, the session records
`<bash-input>…</bash-input>` + `<bash-stdout>…</bash-stdout><bash-stderr>…</bash-stderr>` as one user
message (`phase = "bash"`, redacted) for the next turn. No model turn is started.

`host.binary_changed()` records the binary this process runs at the first ask and later says whether
the file at that path is another one (an install replaced it). `host.input_idle()` says whether a
restart would lose anything (draft, panel, queued line, selection). `host.cli_reexec(args, env)`
restores the console and execs the binary at this process's own path. `lua/core/cli_restart.lua`
uses the three between runs: a new build, `/restart`, or a request file
(`~/.wasm-agent/cli-restart.request`, its text the reason - an agent can write it) restarts the CLI as
`wa chat --resume <session>`, which draws the transcript again. More than three restarts in five
minutes (`WA_CLI_RESTARTS`) are refused. A crash is not restarted: that needs a parent process.

## The console's size

`host.terminal_size()` returns `{columns, rows}` for the console this process draws on, or
`nil` when there is none to ask. It exists because the width a terminal *has* is not the
width a child *knows*: `COLUMNS` is a shell variable on most machines and is not exported
to children, so a CLI that wrapped to `COLUMNS or 80` drew in an 80-column column inside a
120-column window - measured, with `COLUMNS` empty, in the terminal the CLI actually runs
in. `lua/core/platform.columns()` is the Lua side of it: the console first, `COLUMNS`
second, 80 last.

- `nil`, never a zero. A detached or uninitialized console answers *successfully* with
  0x0 rather than failing, and a caller told "80 columns wide by 0 rows" would wrap every
  line to nothing - a blank screen, which is worse than the fallback it replaced.
- The console is asked about **stdout**, not stderr or stdin, because that is where the
  caller draws. A redirected stdout (a transcript, a log) therefore gets `nil`, which is
  the honest answer: there is no width to wrap to.

## Streaming a provider's own protocol

`host.http_sse(method, url, headers_json, body, on_line, timeout_seconds?)` POSTs to an endpoint that answers
`text/event-stream` and hands **each response line** to the Lua callback `on_line(text)` as it
arrives, then returns `{status, lines, termination}` - or `{status, body, termination:"http_error"}`
for a non-200, or `{error, termination}` when the read failed.

The optional overall deadline is 1..86400 integer seconds (default 3600), capped
by the remaining child budget. Header waiting retains `WASM_AGENT_HTTP_RESPONSE_TIMEOUT`;
after headers arrive, `WASM_AGENT_HTTP_READ_TIMEOUT` bounds each silent socket
read, while the overall deadline bounds the entire stream. A healthy SSE body
outlives the header deadline. Foreground and child cancellation interrupt silent
reads through the existing 250ms cancellation slices. Risk: the streaming path
owns this phase transition because ureq 3 carries the preceding header timeout
into its body timing; ordinary HTTP calls retain their existing policy.

**Native Responses progress.** A socket that keeps delivering lines can still be stuck. In one
incident, a peer sent 134,706 lines over 900 seconds, mostly whitespace in an unfinished `run`
argument. It took a peer disconnect to trigger recovery. The Lua Responses adapter now stops
an unfinished tool argument at 16 KiB consecutive whitespace across streamed deltas for that
item (`subscription_argument_padding`). This is a heuristic: even intentional padding of that
size can be cut off. It is not a total size limit on arguments or on normal answer text.

At a safe interruption the adapter checks for queued steering before regenerating the request.
It also checks between incoming frames after 30 seconds without new visible text or a decision
preview, at most once a second. Only pending input makes that quiet check yield. A new round
reads the queue; incomplete tools never dispatch. Without input, padding uses the existing
bounded subscription retry budget and original deadline. Unsafe attempts are not replayed.
This does not poll a silent socket or shorten the HTTP idle bound. See
`scripts/test-native-stream-progress.lua` and `scripts/test-native-steering-progress.lua`.

It exists because `host.http_stream` reads exactly *one* SSE dialect: OpenAI-compatible chunks whose
content lives at `choices[0].delta`, which it maps to the UI's `delta`/`commentary_delta`/`reasoning`
events itself - and, from the same deltas, to the provisional `decision` rows the UI shows while a
tool call is still being written. A provider whose event names, phase semantics and completion rule
are different cannot be expressed as that dialect without flattening it. So the capability is a
**line reader**, and the protocol is the caller's: the caller owns the endpoint, the headers, the
SSE framing, the event mapping and the rule that a stream ending without a terminal event is an
error rather than a short answer. The line reader knows none of it. (Its only caller, the
ChatGPT-subscription wire, was removed on 2026-10-28; the capability stays for the next such
provider.)

The `decision` a tool call publishes is one contract, not a per-provider rendering: `{type:"decision", call_id, name, arguments_text, complete, [previous_call_id],
[arguments_truncated]}`. It is emitted when the model starts writing the call; `arguments_text` is a
preview bounded to 256 code points and trimmed with
the same `… [preview only; complete arguments in result]` note; `complete` is true exactly once,
after the call is finished, and never while its arguments are still streaming. A truncated ordinary
stream (no finish reason and no `[DONE]`) or a cancelled/failed read leaves the row forming, and the
agent's error path closes it as not executed. A changed call id is published with `previous_call_id`
so the window moves the one row instead of stranding it, and a text-only answer emits no `decision`
at all. On replay the rows are reconstructed from the durable `tool_calls`. The reader is pinned to
the expectation fixture `tests/fixtures/decision-events/parity.json` by `rust/wa-capabilities/src/host.rs`.

- The callback runs while the socket is open, so a live stream reaches the UI as it arrives; nothing
  is buffered. A Lua error raised in `on_line` - a cancelled run, an expired deadline - ends the read
  at that line and comes back as `{error, termination:"line_callback_failed"}`.
- `on_line` is required: a call without one is refused, not read into nothing.
- An explicit `false` from `on_line` stops reading successfully with
  `termination:"callback_stopped"`. Nil/omitted returns continue reading. The Lua
  protocol stops after its fully framed terminal event, validates the response
  and releases the socket without waiting for EOF or a trailing HTTP chunk.
- Cancellation is checked per line and the request uses the same shutdown-aware transport as
  `host.http`/`host.http_stream`. `termination` says how the read ended (`eof`, `cancelled`,
  `http_error`, `request_failed`, `read_failed`, `line_callback_failed`, `callback_stopped`); EOF is not an error here,
  because only the protocol's owner can say which event completes a response.
- A line ending at EOF is still a line: the recorded fixture in `tests/fixtures/subscription/` shows
  a Responses endpoint ending at EOF with no `data: [DONE]` sentinel, so a reader waiting for one would call a
  finished stream truncated.

## Node-free QuickJS reactor

`host.quickjs(action,json)` returns exactly one JSON value, including errors.
It hosts the checksum-pinned WASM guest in Wasmtime; there is no Node execution
or fallback. `info` reports embedded assets and carries both original MIT notices.
Start/deliver/admit/close require scoped handles; only Lua dispatch grants tool
permissions/effects. Prepared assets may be embedded at build time, never fetched
by runtime. See [CODEMODE.md](CODEMODE.md) for ABI, limits, provenance, source/embedded
Node-unavailable proofs and the separate benchmark-only Node reference host.

## Which core answers a node (`--core`, `WASM_AGENT_CORE`)

A node runs its Lua either in the native interpreter or inside the `agent-core` component, and the
switch is `core = "component" | "native"` (default `native`): `--core` on `wa serve`, else
`WASM_AGENT_CORE` (also settable in `<home>/.wasm-agent/env`), else a `core` key in
`<home>/.wasm-agent/config.json`. The startup line and `/health`'s `core.mode` both say which one is
in force, because a node that believes it runs one core and runs the other is the failure this must
not allow.

On the component core every node thread, the admission and placement interpreters and every subagent
turn lease an instance from the `agent-core` pool (`WA_AGENT_CORE_WASM`, else
`<components dir>/agent-core.wasm`, else the checkout's build). A node thread keeps its lease for its
life and the guest keeps **one `lua_State`** for the life of the lease (KERNEL.md, "A2.5"): the Lua
core boots on a node thread's first request, not on every one, and a lease that changes hands is reset
so the next caller cannot inherit the previous one's state.
`host.*` is unchanged for the Lua core — same names, same arguments, same answers — because every
call still crosses the one bridge import and is answered by the instance's own native interpreter.
Two things do behave differently, and both are the guest's filesystem and console, not the
capabilities: WASI preopens the process cwd as `.`, so Lua-level `io`/`os` calls on an absolute path
fail inside the guest (use `host.read_file`/`host.write_file`), and the CLI ticker's frames come from
the slot's interpreter rather than the CLI's. Cost, parity results and what is still missing:
[KERNEL.md](KERNEL.md), "A2.4 results" and "A2.5 results".

The pool two knobs an operator can see, both reported by `/health`'s `core` block:
`WASM_AGENT_CORE_POOL_RESERVE_MB` (linear memory one instance reserves, default 64 MiB; times
`memories` it is what the pooling allocator takes as *address space*, `core.reservation_bytes`) and
`WASM_AGENT_CORE_RUN_DEADLINE_MS` (guest-CPU budget of one work item, default 60 s, `0` = none;
`core.run_deadline_ms`, `core.deadlines`). The budget counts guest instructions: a turn waiting on a
model is not charged for it, and a Lua that never returns fails that item and recycles its instance.

## The capability inventory

What this node can do is **data**, not prose. A capability's registration is one row - a name, a
one-line description, an effect class and a handler - in a file under
`rust/wa-capabilities/src/capability_rows/`, one file per area beside the module that implements the
handler. `rust/wa-capabilities/src/capabilities.rs` collects those files (`build.rs` lists the
directory, so a new row file is collected without an edit there) and the interpreter is booted from
the collected rows: a `host.*` function that is not in a row cannot be called, and one that is in a
row is a row below. Each entry carries a name, a one-line description and an effect class
(`read-only`, `writes files`, `runs a process`, `network`, `device`), stably ordered by name so two
nodes can be diffed.

Four surfaces read the same registry, which is why none of them can disagree with what is
actually registered:

| surface | what it answers |
| --- | --- |
| `wa capabilities [--json]` | the whole list, with descriptions; `--json` is the exact text whose sha256 `/health` publishes |
| `GET /health` -> `capabilities` | `{count, names, sha256}` - names and the digest of the list, never the descriptions, because that endpoint is polled |
| sandbox `capabilities()` | the same array, inside a codemode workflow |
| sandbox `describe("exec")` | one entry by exact name |

Inside the sandbox `capabilities()` is this inventory, **not** the `capabilities` tool (which lists
an account's permitted tools and is not admitted inside codemode); the name is spelled the same
because it answers the same question - what can this node do. Both globals are asynchronous, like
`tools.read`, and neither admits an effect: they are metadata over the registry.

That digest is what makes drift visible from outside the process: two nodes agree iff their
`sha256` agrees, and a watcher that already polls `/health` learns that the inventory changed
without downloading it.

The table below is hand-maintained **on purpose**: a test makes it agree with the registry, so a
capability that is registered but undocumented, documented but absent, or documented with the
wrong effect class fails `cargo test -p wa-capabilities capabilities::tests` with the exact names. A generated
block would only prove that the generator ran.

Adding a capability is two edits: one row in its area's file under `capability_rows/`, one row here.

<!-- capability-inventory:begin -->
; One line per capability: name, then effect class. Hand-maintained; checked against the live registry in
; the row files under rust/wa-capabilities/src/capability_rows/ by the drift test in capabilities.rs (cargo test -p wa-capabilities capabilities::tests).
; Lines starting with ";" and blank lines are ignored by the checker.
append_file          writes files
append_bytes         writes files
audio                device
beat                 read-only
binary_changed       read-only
binding_state        read-only
binding_transport    read-only
canonical_path       read-only
capability_inventory read-only
cli_reexec           runs a process
client               device
client_status        read-only
codemode             runs a process
component_mcp        runs a process
components           read-only
db_ready             read-only
disk                 writes files
editor_children      device
editor_footer        device
editor_status        device
editor_wakes         device
editor_notice        device
enqueue_completion   writes files
exec                 runs a process
exec_timeout         read-only
executable_on_path   read-only
fabric_admin         writes files
fabric_call          writes files
fabric_deliver       read-only
fabric_pending       read-only
features             read-only
file_magic           read-only
file_sha256          read-only
getenv               read-only
graph_caps           read-only
graph_explain        read-only
graph_impact         read-only
graph_index          writes files
graph_notify         read-only
graph_overview       read-only
graph_patch_audit    read-only
graph_path           read-only
graph_query          read-only
graph_search         read-only
graph_source         read-only
graph_snapshot       writes files
graph_sources        read-only
graph_stats          read-only
graph_status         read-only
grep                 read-only
hooks                read-only
http                 network
http_sse             network
http_stream          network
input_commands       device
input_editor         device
input_held           device
input_idle           device
input_image          device
input_start          device
input_stop           device
input_take           device
limits_forget        read-only
limits_poll          read-only
limits_start         network
opening_header       device
opening_start         device
invoke               runs a process
isatty               device
jobs                 writes files
keybindings          read-only
list_dir             read-only
link_span            read-only
path_span            read-only
ux_plugins           read-only
ux_plugin            writes files
local_view           device
log                  device
mark_db_ready        writes files
memory               writes files
mesh                 read-only
mesh_call            network
monotonic_ms         read-only
node_identity        read-only
now                  read-only
operation            runs a process
panel                device
path_facts           read-only
path_kind            read-only
paths                read-only
platform             read-only
plugins              read-only
policy_status        read-only
process_identity     read-only
quickjs              runs a process
read_file            read-only
read_image_base64    read-only
read_range           read-only
relay                network
vault_mask           read-only
vault_string_control writes files
remove_file          writes files
rename_file          writes files
resource             writes files
run_cancelled        read-only
run_journal_events   read-only
wake_changed         device
run_journal_arm      device
run_journal_runs     read-only
run_state            read-only
build_identity       read-only
runtime_info         read-only
service              runs a process
selfloop             writes files
sha256               read-only
script_run           read-only
sql_patience         read-only
sign                 read-only
sleep                read-only
sql_exec             writes files
sql_query            read-only
sql_rows             read-only
state                writes files
status_snapshot      device
stt_admin            writes files
stt_call             writes files
stt_deliver          read-only
stt_pending          read-only
stt_submit           writes files
stream               device
subagent             runs a process
system_resources     read-only
telemetry            read-only
terminal_run         runs a process
terminal_size        device
terminal_write       device
ticker               device
transcript_adopt     device
transcript_block     device
transcript_copy      device
transcript_copy_first device
transcript_card      device
  transcript_expand    device
transcript_fold      device
transcript_head      device
transcript_hold      device
transcript_live      device
transcript_rewrite   device
transcript_write     device
uuid                 read-only
verify               read-only
whatsapp_send        network
whatsapp_send_status read-only
whatsapp_approve     network
whatsapp_download    writes files
whatsapp_file        writes files
whatsapp_media       read-only
whatsapp_index       read-only
whatsapp_reactions   read-only
whatsapp_read        read-only
whatsapp_message     read-only
whatsapp_search      read-only
whatsapp_backfill    network
whatsapp_request     network
whatsapp_contacts    read-only
whatsapp_archive     writes files
email_send           network
email_send_status    read-only
email_search         read-only
email_read           read-only
email_media          read-only
write_file           writes files
<!-- capability-inventory:end -->

`host.append_file(path, text)` appends one block of text to a file and puts it **on the device** before it
answers `true`: the file is created owner-only (`0600`) when absent, opened `O_APPEND` so two processes
appending one line each keep both lines, and `fsync`ed. It answers one boolean, never a reason.
`host.write_file` cannot serve that caller: it replaces the whole file atomically (a read-modify-write, so
two writers lose one) and takes its mode from whatever the target already had. The caller is
`lua/core/telemetry.lua`'s audit spool - a security record the ledger refused, which has to survive the
process that saw it.

`host.rename_file(from, to)` and `host.remove_file(path)` are the rest of that story, and they add no reach
beyond `write_file`: `remove_file` does what `write_file(path, "")` already could, and `rename_file`
**refuses an existing target** (so two writers can never both take the same file) and fsyncs both directory
entries. Two processes on one data directory is the normal case here (a `wa serve` and its workers), and the
spool's flush is what they share: the flusher renames the spool to a private `audit-spool.<uuid>.flushing`,
processes that file, appends whatever the ledger still refuses back to `audit-spool.jsonl`, and removes the
private file. An appender only ever appends, so a record written while a flush runs can never be overwritten
by it - the failure mode a read-modify-write had.

## Direct peer calls by hierarchy (`host.mesh_call`)

`host.mesh_call(request_json)` calls a peer **directly**, under the fleet's hierarchy, and is the
client half of [MESH.md](MESH.md) (the design, the roster, the grants and the audit lines live there).
Nothing happens unless `WA_MESH=1`: without the flag the function answers `{ok:false,
 error:"mesh_disabled"}` before it reads a file or opens a socket, and `wa call` never asks for the
mesh at all.

The request is one JSON object:

| field | meaning |
| --- | --- |
| `node` | the peer, by node id or by the name the roster gives it |
| `capability` | what to ask for; it decides the **verb** (`read`/`call`/`control`) the hierarchy checks |
| `args` | the capability's arguments, unchanged |
| `inner_body`, `inner_headers` | the ordinary `/node/call` request the caller also built and signed — carried opaquely, so the target hands *that* to its own node path |
| `peers` | the node's current `/nodes` answer; this is the discovery half, and the rendezvous is never asked by this call |
| `timeout_seconds` | the whole attempt, clamped to 5..600 (default 60) |
| `dry_run` | answer the verdict and stop: no network, no cache write |

The answer always has `ok`. On success it carries `transport:"mesh"`, the peer's `node`/`node_id`,
`address`, `addr_class` (`private`/`public`), the `verb`, the `decision`/`reason` the hierarchy gave,
and the inner `status`/`body` — which the caller then verifies exactly as it verifies any peer reply.
On a refusal it carries `error`:

| `error` | `fallback` | what the caller does |
| --- | --- | --- |
| `mesh_unreachable` | `"relay"` | nobody answered: run today's direct-endpoint/relay path |
| `mesh_denied` | `null` | the caller's own hierarchy or a `deny` grant refused; do **not** fall back |
| `mesh_refused` | `null` | the target refused (`code`, `verified`), including its own hierarchy; do **not** fall back |
| `mesh_unavailable` | `null` | the mesh cannot decide (no roster, bad signature, no policy, this node not in the roster); fail closed |
| `mesh_unknown_node` | `null` | no such peer in the roster |
| `mesh_disabled` | `null` | `WA_MESH` is not `1` |

The `fallback` field is the whole point: a **denial is an answer** and must not be laundered through
the relay, which asks an older authority and would allow it. Only a transport failure says the
caller's existing path may run.

## Component state (`host.state`)

One admin capability, one JSON request: `{action: status|dry-run|export|import|verify, name, path,
replace, target}`. It answers from `rust/wa-state` through `rust/wa-kernel-runtime/src/state_host.rs`, and it is
the operator's view of the rule book in [STATE.md](STATE.md): the schema version, the component id
and semver the namespace belongs to, the build that last migrated it, how many user keys it holds,
an unfinished migration's journal (`{from, to, name, applied}`), how many snapshots exist, and
whether this host carries migration steps for that component.

`status` with no `name` lists every `<component>.state` directory under the component directory.
`dry-run` reports what a migration to `target` would change without writing anything, not even a
timestamp. `export` writes a `WASTATE1` snapshot (zstd, sha256 over the uncompressed payload) to
`path` or to `<name>.state.snapshot-<unix-ms>`; `verify` checks a snapshot's header and checksum
without importing it; `import` refuses a namespace that already holds keys unless `replace` is set,
and always requires the header's component id to match the name it is imported as.

Nothing here reports a key, a value, a payload or a secret: counts, versions, ids and paths only. The
effect class is *writes files* because `export` and `import` do.

## Node governance (`host.policy_status`, `host.telemetry`)

Two read-only capabilities answer "what is this node enforcing, and how is it doing" without a shell
and without a second store. What they report is the same for both service runners: the policy checks,
the per-call telemetry and the bounded stores apply to `wa:kernel@0.1` and `@0.2` alike
([GRANT-POLICY.md](GRANT-POLICY.md#how-the-host-wires-it)). Both are views over state the host already keeps; neither changes
anything, and neither may return message text, a chat id, a kv key, a transcript or a replay record.

`host.policy_status()` returns the grant policy's state as JSON: the policy file's path and load
error, the component and rule counts, the budget counts (capability buckets, per-target buckets,
daily counters, pending approvals), the decision counters, the audit sink's written/rotated/dropped
numbers with its directory's usage, and the last 32 refusals as
`{ts_ms, component, capability, reason}`. Refusals carry **no target**: the audit record names a
target by digest, and this view does not become a second place an id leaks into. A node with no
policy file says so (`loaded: false`) instead of pretending it decided something; the decisions it
then refuses are the crate's sensitive-capability defaults
([GRANT-POLICY.md](GRANT-POLICY.md#what-changed-for-a-node-that-had-no-policy-file)).

`host.telemetry(request_json_or_format)` returns at most 256 KiB of text - a truncation says so on
its last line: `""`/`{"format":"json"}` for the whole picture (stats, registry, bounded stores,
policy summary), `"prometheus"` for the scrape, and `"stats"`, `"store"`, `"rollups"`, `"traces"` for
one section. Percentiles are bucket estimates with `count` beside them, gauges are last-write-wins,
and every cap that was hit is a counter rather than missing data
([TELEMETRY.md](TELEMETRY.md#where-the-host-records)).

The bounded stores both of them read are the node's own: `<home>/.wasm-agent/audit/` (32 MiB),
`/telemetry/` (256 MiB), `/replays/` (500 MiB, 7 days) and one 50 MiB log per service component. Each
reports usage and percentage and writes one line to the node's log at 80 %
([REPLAY.md](REPLAY.md#wiring-status-and-the-precise-todo)).

## Audio (`host.audio`)

`host.audio(action, args_json)` is the device-effect transport for voice, and it is deliberately a
*file-backed* null implementation: no microphone, no network, no browser API. Voice itself is the
`voice` WASM plugin (`rust/plugins/voice`, installed as `voice.wasm`), which owns frame
segmentation, energy/ZCR voice-activity detection, utterance events and the wake-word match
interface; this capability only moves PCM.

- `capture` takes `{path, rate, channels, chunk_ms}` and returns the next chunk of PCM as
  `{path, pcm_base64, rate, channels, samples, offset, eof}` - `offset` is the sample index of the
  chunk's first sample and `eof` marks the last one. It returns **nil** when there is no source (the
  file is absent, or the source has been read to the end): a missing value is `nil`, never a zero
  valued one. A `rate` or `channels` that disagrees with the file is refused
  (`audio_rate_mismatch`, `audio_channels_mismatch`), never silently resampled.
- `play` takes `{path, rate, channels, samples | pcm_base64, final}` and appends PCM to a WAV sink,
  rewriting the complete file on every call so a reader never sees a header that disagrees with the
  data. It returns `{path, rate, channels, samples, bytes}`.

Both calls are confined to one declared root - `WASM_AGENT_AUDIO_ROOT`, or
`<home>/.wasm-agent/audio` - and containment is checked on the *canonical* path, so a symlink or a
`..` component that leaves the root is refused (`audio_path_outside_root:<path>`), never treated as
`nil`. The WAV reader is hand-written (RIFF/WAVE, 16-bit PCM) so this wave adds no dependency to the
shipped binary, and every refusal is a name: the tests pin them.

## Email (`host.email_send`, `host.email_send_status`, `host.email_search`, `host.email_read`, `host.email_media`)

The email connector (`docs/EMAIL-CONNECTOR.md`) exposes the same two shapes as WhatsApp: an effect is a job
on the shared durable queue and a question is a job on the index queue, answered by the `wa-email` component
out of its own kv.

`host.email_send({to, cc?, subject, body, in_reply_to?, attachments?})` validates the addresses (exact
addr-specs: a display name or a bare word is refused with `email_send_bad_to`), checks the `email.send`
policy for the recipient digest (`email:<n>rcpt:<digest>`, never an address) and enqueues on
`email.outbox` with the dedupe key `sha256(to|cc|subject|body|in_reply_to)`. It answers
`{ok, id, state:"queued", queue, deduped, recipients, note}` - a job id, never a delivery.
`host.email_send_status({id})` answers the job: `queued`, `sending`, `done` with the server's `message_id`,
or a `reason`. Neither answer ever carries a subject or a body.

`host.email_search({q?, from?, subject?, mailbox?, since?, until?, has_attachment?, limit?})`,
`host.email_read({mailbox?, uid?, before?, limit?})` and `host.email_media({uid, mailbox?})` enqueue on
`email.query` and answer with the component's bounded answer (`matched`/`returned`/`truncated`, or a page
with `has_more`/`next_before`). A question with no narrowing is refused with `email_empty_query`.

## WhatsApp index archives (`host.whatsapp_archive`)

`host.whatsapp_archive({action, month?, to?, keep_local?, keep_days?, part?, parts?, bytes?})` is the
node's half of index retention: the monthly cut of a month that left the 180-day window into one
compressed and sealed file, the list, the push to another disk or node with the digest verified on
arrival, restore and unload of one month, and the 360-day expiry. The rules, the file format and the
bounds are `docs/WHATSAPP-ARCHIVE.md`; the operations are `rust/wa-whatsapp-archive` and this module is
the seam to the node's kv, keystore, disk and mesh.

`wa whatsapp archive list|cut|restore|unload|push|expire` is the operator's door to it
(`lua/core/whatsapp_archive_cli.lua`), and a peer calls the same capability with `action: "receive"` to
accept a pushed archive. Master-only, writes files, and its answers carry a month, counts, a digest, a
path and a node name - never a message, a chat id or a key.

## WhatsApp explicit sends (`host.whatsapp_send`, `host.whatsapp_send_status`)

Two capabilities, one path: an explicit message somebody asked for is a **job on the shared queue**,
not a side channel. `host.whatsapp_send({chat, text, reply_to?, mentions?})` validates the exact JID
(`<digits>@s.whatsapp.net`, `<digits>@lid`, `<digits>@g.us`), asks the node's `whatsapp.send` policy
for the target `chat:<jid>`, and enqueues on `wa:queue` under the queue name `whatsapp.outbox` with
`fresh_for_ms: 300000`, `max_attempts: 3` and `dedupe_key: sha256(chat|text|reply_to)`. It answers
`{ok, id, state: "queued", deduped}` - an id, never a delivery claim.
`host.whatsapp_send_status({id})` answers `{ok, id, state, attempts}` plus `message_id` once the
component settled the job as `done`, or `reason` while it has not.

The `wa-whatsapp` component consumes that queue (its manifest grants the `worker` interface on that
one namespace) and does the send; the refusals are names on both sides - at the producer
`whatsapp_send_bad_chat`, `whatsapp_send_unsupported_chat`, `whatsapp_send_empty_text`,
`whatsapp_send_text_too_long`, `whatsapp_send_bad_reply_to`, `whatsapp_send_too_many_mentions`,
`whatsapp_send_policy_denied` (with the policy's own `reason`, e.g. `no_policy` or `target_denied`),
`whatsapp_send_rate_limited` (with `retry_after_ms`), `whatsapp_send_queue_full`; at the component
`bad_chat`, `stale`, … in the job's `last_error`. Nothing here puts a chat id or message text in an
answer, a log line or an alert reason: the audit record names the target by digest, and the payload
lives only in the queue's kv until the job is settled and reaped.

Why the policy check is at the producer: the per-chat and daily budgets are the node's, and a
component has no policy interface - one that could ask "may I?" could answer "yes". The physical frame
the component writes still passes the kernel's opaque-send cap, so an explicit send is gated twice.
[GRANT-POLICY.md](GRANT-POLICY.md#the-shipped-default) has the rule, and
[SERVICE-COMPONENTS.md](SERVICE-COMPONENTS.md) has the component side.

## Operator approval of outgoing WhatsApp drafts (`host.whatsapp_approve`)

One capability for the operator's side of the gate described in [APPROVE.md](APPROVE.md). While
approval is ON for a chat, `host.whatsapp_send` queues **nothing** for it and answers
`{ok, state: "pending", draft, approval: "waiting", effect: "none"}`; the message waits as a draft file
under the node's own root, and this capability is how a person sees it and decides it.

`host.whatsapp_approve({action})`:

| action | arguments | answer |
| --- | --- | --- |
| `status` | `draft` | `{ok, draft:{handle, state, chat, text, outcome, job, message_id, final, note}}`, with the outbox job's own outcome folded in |
| `list` | - | `{ok, drafts:[…], waiting}` - oldest first |
| `policy` | - | `{ok, on, mode, chats, updated_at}` |
| `policy_set` | `on?`, `mode?` (`all`/`only`/`except`), `chats?` | the policy after the change |
| `decide` | `draft`, `decision` (`send`/`edit`/`reject`/`cancel`), `text?`, `note?` | the settled draft, plus the job id for a send |

A decision is the only thing that enqueues, and it takes the send's own path (`whatsapp_send::commit`:
the `whatsapp.send` policy check and the queue) - so an approved message is charged, audited and
refused exactly like one that never needed approval. Refusals are words:
`whatsapp_approve_unknown_draft`, `whatsapp_approve_already_decided` (a second `send` on one handle
would be a second message), `whatsapp_approve_unknown_decision`, `whatsapp_approve_text_required`,
`whatsapp_approve_bad_mode`, `whatsapp_approve_draft_required`, `whatsapp_approve_unknown_action`. An
absent or unreadable `policy.json` is OFF, never ON: the one direction a broken switch may fail in.

## WhatsApp message index (`host.whatsapp_contacts`, `search`, `read`, `message`, `reactions`, `media`, `download`)

Six read-shaped capabilities over the index the `wa-whatsapp` component keeps of **every** message it
receives (text, image, video, audio and voice notes, documents, stickers, locations, contact cards,
polls, and reactions/edits/deletions as events), in the component's own kv namespace. The transport is
the explicit send's: a question is a **job on the shared queue**, queue name `whatsapp.query`
(`fresh_for_ms: 120000`, `max_attempts: 2`, `dedupe_key` = the request itself), which the component
consumes as a `worker` and settles with `done(answer)` - see
[SERVICE-COMPONENTS.md](SERVICE-COMPONENTS.md#the-message-index).

| capability | arguments | answers |
| --- | --- | --- |
| `whatsapp_contacts` | `q?, limit` | `candidates[{chat, type, name, name_source, matched, confidence, messages, last_at, at_local, at_iso, names[], jid?}], count, matched, ambiguous, truncated`, and `chat` when one match is clear |
| `whatsapp_search` | `q?, chat?, kind?, from?, since?, until?, limit` (one of the four narrowings is required) | `hits[{chat, chat_name, id, at, at_local, at_iso, from{jid,name,own}, kind, text, text_truncated, full?, reply_to?, media?, score}], count, matched, candidates, truncated` |
| `whatsapp_read` | `chat (an exact JID **or a name**), before?, limit` | `header{chat, type, name, name_source, messages, unread:null, participants?}`, `resolved?` (how a name became a chat), `messages[...]` newest first in the shape above, `has_more`, `next_before`; reactions folded onto what they answer |
| `whatsapp_message` | `chat, id` | `message{chat, id, ts, sender, sender_name, kind, text, own, edited?, deleted?, unsupported?, source?}` with the **full stored text** - the exact value an operator reply source and a sent-message echo are compared against |
| `whatsapp_reactions` | `chat, id` | `reactions[{sender, emoji, ts}], count, by_emoji` |
| `whatsapp_media` | `chat, id` | the media metadata: `mime, filename, size, sha256, duration_s, pages`, plus place/contact/poll |
| `whatsapp_download` | `chat, id` | the decrypted bytes on disk: `{path, bytes, mime, filename, sha256}` |

*Text* is accent-folded on both sides (`Ação` and `acao` are the same token; `Relatório.pdf` is
findable as `relatorio`), and a query is an AND over its tokens with the exact phrase ranked first.
`matched` is how many records the search ranked (it ranks the newest 400 candidates, and
`candidates` says how many the narrowing offered before that cap). The answer carries snippets
(bounded at 280 characters) and its total size is bounded below the queue's result cap, so a search that matches too much is a shorter list with `truncated: true`, never
a failed call. `q` has a `since`/`until` window in Unix milliseconds (epoch seconds are accepted).

`whatsapp_download` is the one with an effect: the component decrypts the media with the keys it kept
from the message and hands the plaintext back on the job's progress stream (the queue's bounded byte
channel, 512 KiB by default); this side writes it into `<components>/wa-whatsapp.downloads/` - a
bounded directory (64 files, 64 MiB, oldest evicted first) - and answers with the path. The media key
and the direct path never appear in an answer, only in the component's own namespace.

The wait is bounded. If the component has not answered within two seconds the call returns
`whatsapp_<op>_slow` with the job `id` and `retry: true`; the same call again reads the same job
(the dedupe key is the request), so a slow answer is never a lost one. A refusal names itself
(`whatsapp_search_empty_query`, `whatsapp_read_bad_chat`, `whatsapp_read_chat_ambiguous`,
`whatsapp_read_chat_not_found`, `whatsapp_download_not_indexed`,
`whatsapp_download_too_large` with `size` and `max_bytes`, …) and every one of them has `effect:
"none"`. No capability here logs a message or a chat: the component's lines carry ids, kinds and
counts.

## Adding a capability

Where the code for one lives, after the host was split into crates (docs/KERNEL.md, "The crate
split"): the row goes in an area's file under `rust/wa-capabilities/src/capability_rows/` (a row file
added there is collected with no edit anywhere else) and the function itself in
`rust/wa-capabilities/src/host.rs`; a capability that answers on the console draws through `wa-term`, one
that asks the policy or records telemetry through `wa-governance`, one that runs a component through
`wa-kernel-runtime`, and one that signs or reaches the network identity through `wa-rendezvous`. The
interpreter, the Lua ABI and the shared JSON answer are `wa-host-support`. Adding a capability therefore
rebuilds the capability crate and the binary, not the runtime or the policy.

`host.operation('start', args_json)` accepts either a shell `command` or a native
`program` with an `args` string array. Native program names resolve through PATH;
explicit paths must be native absolute paths. These forms are mutually exclusive.
Both retain the same deadline, cancellation, process-tree containment and durable
operation evidence. A native `program` launch means a shell launcher cannot become the
reported completion boundary for a response.

The same capability exposes indexed `relevant {cwd,after?,limit?}` lookup,
explicit legacy `index {evidence}` import, and exact-state `reconcile` with owner
boot, drain and external-effect evidence. Admission is indexed before spawn;
actual effective cwd and OS-held boot identity are durable. Import never trusts
manual age/output-based settlement over unresolved saved originals, and a live
or unknown owner refuses reconciliation. Lua callers can set
`expected_state_json=host.read_file(state_path)` instead of an `expected_state`
object; the raw string survives ordinary `json.encode` with explicit nulls and
numeric/container fidelity intact. Both forms at once refuse; all exact-state,
owner and effect checks remain unchanged. See [WAVE-CONVERGENCE.md](WAVE-CONVERGENCE.md)
for inputs, migration/quiescence and preservation boundaries.

`host.canonical_path(path)` resolves an existing path through symlinks and junctions
and returns its absolute native location (with `/` separators), or `nil` if it
cannot be resolved. Workspace removal compares this with the canonical managed
root before passing a verified target to Git.

`host.resource(action, args_json)` provides atomic named-resource ownership in
`host.paths().data/resources/claims.sqlite`. Lua chooses keys and authorization.
`claim` takes `principal`, `session`, `run`, and an array of `keys`; it acquires all
or none. `finish` releases that run's known-settled claims, while `uncertain`
retains them. `list` returns durable ownership. `reconcile` requires the exact
`key`, `principal`, `run` and nonempty `evidence`, and refuses live owners. An
OS-held SQLite lease proves process liveness; elapsed time is never that proof.
Every operation returns a JSON value, including visible storage/refusal errors.

Explicit external `quarantine_retire` is a separate, operator item-pinned
risk disposition for operations/claims; `quarantine_validate` reads verified
archive/policy pins. Neither is execution settlement. Live owners refuse,
original outcomes remain unknown and missing/moved operation archives restore
allocation blockers. There is no model/HTTP exposure or default sweep. See
[QUARANTINED-RETIREMENT.md](QUARANTINED-RETIREMENT.md) for authorization,
archive, mutation and trusted-boundary limits.

The additive held-target contract is specified in
[NATIVE-TARGET-RESOURCE.md](NATIVE-TARGET-RESOURCE.md). `claim` also returns the
actual granted `claims`; `list` retains its existing `claims` fields and adds
`schema:1`, `kind:"resource-inventory"`, `complete`, `identities_complete`, and per-claim typed identity
and OS-lease observations. Missing identity is JSON `null`, never fabricated.
No historical claim is backfilled or cleared. `target_inspect`, `target_hold`,
`target_check` and `target_release` bind to the current thread's existing
successful session claim, not a second operation manager boot or supplied owner.

`current_executor_observe` is a separate read-only observation of this thread's
successful session claim and actual native creation identity. Its only optional
arguments are `child_process_id` and `operation_id`, selectors whose live direct-parent relationship
and creation generations are observed by the OS and tied to the exact owned
in-memory launch and current run. It validates the retained
current owner/boot/run/claim generation; supplied owner or receipt fields refuse.
It writes no target claim/history and always returns `global_identity_safety:false`,
`production_registry_admission:false`, and `effect_authorized:false`. It cannot
resolve a production legacy inventory or authorize an effect by itself.

`host.binding_state('read'|'cas',args_json)` provides private atomic binding-file
storage, with full-object expected-state equality under an OS file lock. CAS
refuses corrupt/unreadable or moved state; Unix temporary and final files are
mode 0600. `host.binding_transport('preflight'|'start'|'status')` owns one outbound-only
capability interpreter under a per-home exclusive SQLite lease, released by the
OS on process exit. It runs the Lua binding tick without inference or an inbound
listener. Start is a receipt, not registration/attachment proof. No model tool
exposes these controls. Local consent, pin/protocol checks, exact signed requests
and acceptance/revocation policy live in [BINDING.md](BINDING.md), not the host.

`host.monotonic_ms()` measures elapsed time within a process. Use `host.now()` only
for cross-process event timestamps. `host.runtime_info()` returns version, OS,
architecture, PID, a process-unique `boot_id`, and the SHA-256 of the executable
(computed once per process). `host.enqueue_completion(args_json)` is an internal
bounded scheduler capability: Lua checks the completion outbox, parent ownership
and current authority; Rust enqueues one background work item under ordinary
same-session serialization. It has no model tool or HTTP route. An accepted
receipt is not delivery; interrupted admissions are unknown and never replayed.
`host.system_resources()` returns a fresh advisory sample of CPU use, logical cores,
physical memory and free/total bytes on the filesystem containing the node workspace.
Unavailable measurements are `nil`; zero is never substituted for missing capacity.
`host.system_resources('{"quick":true}')` answers the same sample without the CPU
delta, which costs a deliberate 120 ms window between two
`/proc/stat` reads; the quick answer sets `cpu.used_percent` to `null` and names the reason in
`cpu.unmeasured`, so an unmeasured figure can never be read as an idle machine. Who pays the window is the
caller's choice: `nodes.list` builds its local row from the full sample unless the caller passes
`quick_resources`, and only the callers that never read a resource sample do - `nodes.find` (the path
every remote call takes), the federation refresh before a turn's first model call, and the landing's
node-name helper. Every caller that SHOWS the row - `wa nodes` and the window through `nodes_cli`, the
nodes tool's list, `fleetview` - passes no option and keeps the measured figure.
The Lua loader records hashes in `LOADED_SOURCES` before evaluating each module.
HTTP clients reuse their connection pool. Stream results include provider request
ID, first-content/reasoning/tool-delta latency and `stream_complete`; EOF without
a finish reason is an incomplete response, never an executable partial tool call.
Heartbeat helper threads retain their owning worker ID.

1. Implement `pub extern "C" fn name(l: *mut LuaState) -> c_int` in
   `rust/wa-capabilities/src/host.rs`; return `1` with a value, push `nil` for absent.
2. Register it in `main.rs` (`lua.register("name", host::name)`).
3. Wrap it in a Lua module that tolerates it being missing.
4. Test it on both platforms — `scripts/test-windows.ps1` exists because the
   Linux-only assumptions above all passed on Linux.
