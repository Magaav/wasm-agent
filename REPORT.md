# connector-supervisor

Branch `change/connector-supervisor` in `wt/`, base `origin/main` = c9b2d5f72. Committed locally, not pushed.
Node: omarchy (avell). Binary: `/home/victor/wasm-agent/target/m-connector-supervisor/release/wa` (built here with
`WA_CODEMODE_BUILD_ASSETS=/home/victor/Work/missions/_retired/codeact-fix/codemode-assets`).
Every measurement below ran in a scratch `WASM_AGENT_HOME` under `/tmp/mcpsup` against the real fixture stdio peer
(`scripts/fixtures/mcp-peer.mjs`), with real SQLite and real operations. No peer node, no installer row, no push.

## 1. What a connector error costs TODAY (measured first, base c9b2d5f72)

The brief guessed "dead for ~120 s". Measured: there are TWO causes and the worse one has no timer at all.

| what was done (real process, real signal) | base behaviour | how long |
|---|---|---|
| 1 read through a live session (healthy) | ok | - |
| `kill -9` the session child BETWEEN two calls, then one more read | `mcp_session_unavailable` in **1 ms**, and the same on **every** later call | **no bound** - the pool kept the dead slot, nothing ever released it |
| a call issued while the child was still up, its reply lost (only the acknowledgement's request_id does not match) | `mcp_session_reply_unverified`, `outcome=unknown`, 2 durable rows kept (marker + `:at`) | next call: `mcp_connection_uncertain` |
| that reservation, then the same read again | refused until the stamp is older than `READ_UNCERTAIN_EXPIRY_S=120` | **120 s** (proved: backdating `:at` by 121 s turned the same call green with `reconciled.reason=read_expired`) |

Why: (a) the status check before the POST restarted only a session that had settled **successfully**, and a killed
child settles with an error - so the slot was kept and every call answered `mcp_session_unavailable` for ever;
(b) a POST that met a closed port answered `{"error":"io: Connection refused (os error 111)"}` (measured), which the
code could not tell from a lost reply, so it took a reservation and made the connector wait 120 s for a call that was
never delivered.

Also measured: the two refusals of the same name did not agree - the one built from the stored marker carried no
`retry_after_s` and no note; the one built from the live slot carried both, so a caller reading the field learned
the waiting rule only half the time.

## 2. What changed (hunks)

```
 lua/core/mcp_session.lua  | 102 +++++++++++++++++++++++++++++++++++++++++++----   (95 +, 7 -)
 lua/core/mcp_command.lua  |  34 +++++++++++++++-                                  (33 +, 1 -)
 scripts/test.sh           |   6 +++                                             (a row, with the reason)
 scripts/fast-path.exclude |   4 ++                                               (the row is not fast-path)
 scripts/test-mcp-supervisor.lua (new, 100 lines)                                   the row itself
```

`lua/core/mcp_session.lua`
- `M.not_submitted(text)`: the connect-phase texts only (`connection refused`, `actively refused`, `failed to lookup`,
  `no route to host`, `network is unreachable`, `connection attempt failed`). A timeout, a reset after the write or a
  lost reply are NOT in the list, so those keep their reservation exactly as before.
- a call that was provably never submitted is retried **once, in place**: the two reservation rows are released (and
  the release is verified, `changes==2`), the session that could not answer is cancelled and dropped from the pool,
  one fresh session is started and the same call is written and sent again. Nothing was issued, so this is not a replay.
- a session whose operation has **settled at all** (killed, crashed, or its own idle exit) is dropped and replaced by
  one fresh session **inside the same call**; a second one is not replaced again, so a connector that cannot stay up
  answers under its own name instead of looping.
- the lifecycle row `mcp.session.v1:<connector id>` = `{state, at, restarts, because, operation_id}` with four states:
  `started`, `healthy`, `restarting`, `stopped`. `stopped` is written only after the operation the child ran has
  settled, so it never describes a child that is still running.
- `M.uncertain_note()` and `retry_after_s`: the two `mcp_connection_uncertain` refusals now say the same thing.

`lua/core/mcp_command.lua`
- `session_row(id)` (memoised module load) and `entry.session` on a local connector: /mcp reads the connector's life
  from the row above.
- `M.session_line(session)`, and one line in the connector's detail page.

## 3. Rows (each count is that row's own output)

| row | output |
|---|---|
| `scripts/test-mcp-supervisor.lua` (new) | `test-mcp-supervisor: 24 checks passed` |
| `scripts/test-mcp-session-settlement.lua` | `test-mcp-session-settlement: 22 checks passed` |
| `scripts/test-mcp-command.lua` | `mcp command ok (136 checks, 0 skipped; no server spawned, no peer called)` |
| `scripts/test-mcp-list.lua` | `mcp list ok (101 checks)` + `measured: wa mcp list with an hour-old catalogue 2 ms` |
| `scripts/test-mcp-registry-state.lua` | `test-mcp-registry-state: 24 checks passed` |
| `scripts/test-mcp-recovery.cjs` (source + embedded) | `{"ok":true,"modes":[source/submit 21, source/reopen 8, embedded/submit 21, embedded/reopen 8]}` |
| `node --test` mcp group (test-mcp.mjs, test-mcp-session.mjs, test-mcp-request-seal.mjs, test-mcp-runtime-closure.mjs) | 20 pass, **1 fail - pre-existing**, see below |

The new row is Victor's test, run as a row: real probe, real read, then the session child killed with a real signal
between two calls (the next read works, one restart counted, `because=ended`), then killed **inside** a call (that
call is retried once, `because=not_submitted`, **zero** reservation rows left), then `close` (settled, state
`stopped`, and `pgrep` on this row's own seed directory finds **no process**). The kill and the process check are
scoped to the row's own scratch home, so the row cannot kill a connector of the node it runs on.

## 4. Model-facing delta: 0 bytes on a healthy call

Measured, same cwd, same scratch home shape, same fixture connector, base vs branch:

| | base | branch |
|---|---|---|
| model-facing tool catalogue | 64324 B, sha `693d4354…` | 64324 B, sha `693d4354…` |
| system prompt (`agent.system_prompt('master',…,'lean')`) | 25011 B, sha `ba77eafa…` | 25011 B, sha `ba77eafa…` |
| the connector's own tool list | 208 B, schema hash `78371308…` | 208 B, schema hash `78371308…` |

No prompt text, no tool description, no schema, no guideline changed. The only model-visible difference is on an
**error** path: `mcp_connection_uncertain` now always carries `retry_after_s=120` and the note it already carried on
one of its two paths (+ the same words, not new ones). On the path that already carried them the bytes are identical.
No before/after on the stub-model rows or recorded real tasks was run: with a 0-byte healthy delta there is nothing
for those rows to differ on, and no provider is reachable from this node.

## 5. Texts a person reads (for Fable, before landing)

New words in the /mcp detail page, one line, only when the connector has had a session:

- `session: healthy · less than a minute ago`
- `session: restarting · restarted once (its process ended) · 12 s ago`
- `session: stopped · 2 min ago`
- state words: `starting`, `healthy`, `restarting`, `stopped`; restarts as `once` / `N times`
- reasons: `it had gone idle`, `its process ended`, `a call could not be sent`

Measured rendering: `state: connected · 1 callable now (approved 1, discovered 1)` then
`session: stopped · less than a minute ago`.

No doc was edited: `docs/MCP.md` should gain one paragraph about the retry and the four states - not written here
because it is a text a person reads. Say the word and it is one hunk.

## 6. Item 4 - linked, not duplicated

The schema validator's `const`/`oneOf` work is `_queue/.taken-mcp-write-tools-are-callable.md` (items 1-2 and the
24/11 20:45Z "no schema keyword can make a tool uncallable" acceptance). Nothing here repeats it, and this mission
changed no validator behaviour.

## 7. Pre-existing failure (named, not mine)

`scripts/test-mcp-runtime-closure.mjs` - `every MCP runtime list is the real import closure of the servers the node
spawns`: `TypeError: Cannot read properties of null (reading '1')` at line 29. It fails identically on base with my
four files stashed (verified by stashing them and re-running), so it is red on `origin/main` and this mission did not
cause it. Not fixed: it reads the runtime file set (`M.RUNTIME`), which this mission does not touch.

## 8. What is NOT done, and what is still unknown

- **The grandchild.** The lifecycle covers the stdio child this node starts (`mcp-session.mjs`). The connector server
  that session spawns in turn (`mcp-peer.mjs`, and a real connector's own program) lives inside
  `scripts/mcp-session.mjs`, which `lua/core/secret_guard.lua` refuses to any agent tool by name (it is in
  `M.RUNTIME`: the code an approved connector runs). So a kill of the connector server *inside* a live session is
  still that file's own affair, and I could neither read nor change it.
  MEASURED that a stop takes the grandchild with it: pids before `close` = session 1267047, peers 1266923 +
  **1267080**; after `close` (settled) and 2 s: sessions none, peers `1266923` only - the one peer older than this
  run's session, i.e. not ours. The session and the peer it started were both gone.
- **One unresolved observation, said as an observation.** A *stop* is clean (row and measurement above). A scratch
  script that dies with a Lua error after starting a session is *not* reliably clean: at 01:04Z the session
  (pid 1171647, ppid 1128 - adopted by init) and its peer (1171679) were still running 16 s later with no supervisor
  for that home left; a later peer (1266923) outlived its run too. But two deliberate crash reproductions (start a
  session, then `error(...)`) left **nothing** behind, on base and on this branch, checked 1.5 s after. I therefore
  claim nothing about a crash and name the pids: what cleans up, and when it does not, is the operations supervisor's
  own question (`rust/wa-operations-supervisor`), which this mission did not change.
- **The full gate was not run** (`scripts/test.sh`). The rows above are the ones this change can move, run one by one
  on the built binary. The rest of the suite was not executed, so this is not a gate verdict.
- **Installer/peer rows: none.** Nothing was installed (`~/.local/bin` untouched, `installed.txt` untouched) and no
  peer node was used.

## Amendments

None received: no `[amendment …]` message arrived during this mission, and `brief.md` is absent from the worktree
(the brief reached me only as `prompt.md` in the mission directory).
