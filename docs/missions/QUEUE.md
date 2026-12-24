# wasm-agent mission queue (orchestrator: Claude; executor: wa on avell, codemode)

Order chosen 18/11: unblock missions first, then the vault, then the folder model on top of both.

| # | mission | state | why here |
|---|---|---|---|
| 1 | change/harness-fixes (62c3c064) | done, tests re-run green; review + land | unblocks every mission on avell (CodeAct, wave refusal, run lock) |
| 2 | change/harness-fixes-rust | running | sentinel withdraw, log spam, rendezvous address; same area as 1 |
| 3 | change/vault-one (5cd9a710) | CLOSED 14/12, NEVER LANDED (read "done" for 25 days; law 21): its fleet SSH recovery was re-done and landed as 551eebdb0 (post-quantum, masters-only); the root-key durability it lacked is the vault-durable-slots work | superseded |
| 3b | factory-boring | queued (brief factory-boring.md) | Victor 14/12: every friction of 13-14/12 made deterministic so a low-reasoning agent drives `wa factory` with no friction; one item per landing |
| 4 | change/fleet-wire | queued (brief fleet-wire.md) | Victor 18/11 "i like automatic": SSH access updates on mesh attach; needs 3 landed; mesh/vault area, can run beside 5 |
| 5 | change/session-home | queued (brief session-home.md) | one lazy folder per session; needs 1 and 3 landed |
| 6 | change/vault-git-helper | to brief | git/gh credentials through the vault, one repo first |
| 7 | change/guard-wait | to brief | progress guard counts a wait on a running operation as progress (weakness 10) |
| 8 | change/polish-1811 | queued (brief polish-1811.md) | 7 frictions from Victor's real session 378934d2; after guard-wait (same area) |
| 9 | change/python-codeact | queued (brief python-codeact.md) | Victor 18/11 "all the way": js + py peer run blocks, one WIT tool bridge, composition, locked libraries; after polish-1811 (same files) |
| 10 | change/green-main | to brief | main has pre-existing failures (5 sentinel, 2 mesh relay, 6 Lua rows, stale ENVELOPE.md); every mission re-proves them |
| 11 | project manifest, GitHub App token minting | later | after 5 proves the helper |
| 12 | proof suite rebuild | in progress: change/suite-code-batch | Replace the deleted batch driver on native, one-shot and pooled cores; verify wa:codemode open/advance/finish and reject fallback. Inventory is not execution evidence. |

Rules: one mission per area at a time (missions 1/3/4 touch the same Lua); max 3 on avell; launcher puts
the toolchain on PATH, runs codemode from the mission dir, says "build here only".

Mission reports live in docs/missions/reports/<mission>.md, never at the repo root.

Approved 18/11 (Victor "ok"): land harness-fixes first, rebase vault-one on it; after deploy migrate avell's and the laptop's live vault keys with `wa vault import-legacy`, switch nodes to `wa vault serve`, only then stop the Python service. Real-node fleet enrollment still per node with Victor's go.

## Status 18/11 ~10:10 BRT
- Ready to land: harness-land (97ef887f, 4 rounds, reviewed; mesh pin 11/11), release-glibc (d275a7ba, reviewed).
- Landing blocked: main is red on avell (13 pre-existing); `wa land` gate cannot pass -> change/green-main now on the
  critical path (base harness-land). Preflight done: oc-in remote added on avell; main push via openclaw (GitHub OK);
  signing via the laptop wa-vault container API (work has no admin token); ring `--ring work:binary,avell:binary,
  mail:binary,openclaw:binary` (nextcloud out until its key is installed).
- Proposal (later): baseline-aware gate - fail only on reds not present on the base, so a red main never deadlocks
  landing again.
- Running: green-main, vault-one r2, mission-fabric r2, guard-wait. Done, waiting: fleet-wire (rebase on vault-one r2).

## Victor 18/11 ~10:30: the mastermind direction
- Quota: opencode-go 7d at 99% (5h 13%, 30d 60%). No new launches until Victor's bigger key is wired (vaults on
  avell + laptop, via the write-only /login door, never read). Then relaunch green-main (died: guard on a codemode
  wait, 0 files changed), and anything the cap kills.
- New: change/fleet-view (Fleet View: `<` panel of nodes + sessions, enter/back, read-only live view) and
  change/mastermind: refine the EXISTING fork/spawn/subagent machinery (brutal refinement, meticulous tests, polish), every subsession visible in Fleet View; prompt text verbatim to Victor first.
- Order: round 1 land (harness-land + release-glibc + green-main + guard-wait + mission-fabric + missions-docs)
  -> fleet-view (UI, can run beside vault-one) -> mastermind (needs mission.sh, guard-wait, fleet-view landed)
  -> from then on Claude talks to wa's master instead of driving missions itself, and measures the parity.
- New (Victor 18/11): change/fabric-bridge - wa serves its fabric API as an MCP server (`wa bridge serve`) so
  other harnesses (Claude Code first) drive it; ONE fabric API shared by in-CLI orchestration, Fleet View and the
  bridge. Order: fleet-view -> mastermind (defines the fabric API) -> fabric-bridge -> Claude connects to it.
- Order decided 18/11: mastermind (fabric API + fork/spawn refinement) -> in parallel fleet-view (CLI face) and
  fabric-bridge (MCP face `wa-fabric`, full orchestration tool set) -> Claude connects to wa-fabric.
- Approved 18/11 (Victor "go"): change/ab-actions - JSON vs codemode vs CodeAct on 4 read-only real tasks, 3 runs
  each, decision rule fixed up front; runs right after landing round 1 is deployed; baseline for python-codeact.

## 13/12 (owner: session 172e2b45 on avell; Victor: "you own everything ... go until finished e2e")

The 18/11-03/12 entries above are history; this is the live queue.

| # | mission | state | why here |
|---|---|---|---|
| 1 | change/connector-token-via-vault | staged 13/12, brief `~/Work/missions/connector-token-via-vault/brief.md` | finishes C2 of mcp-creation-is-boring (C2b client via the vault route, C2c `/mcp <id> login`) under Fable's 03/12 rulings; env-file tokens go stale per process and leak to agent shells; then avell's vault swap and colmeio-cloud through the vault |
| 2 | change/console-stream | **landed** (phases 0-2: one complete frame, the prompt at Enter; phase 3 / end state 7: the run-journal follower and the console wake hold), brief `~/Work/missions/console-stream/brief.md` | what was left moved to console-stream-2 |
| 2b | change/console-stream-2 | **done on the branch, waiting for review and landing** (14/12), brief `~/Work/missions/console-stream-2/brief.md`, report `~/Work/missions/console-stream-2/REPORT.md` | A: pair rehearsal - `fleet-install.sh` refused a mismatched `wa`/`wa-term` (`term_protocol=` in `--build-info`), a mismatch is said once with what to do; B: `wa:terminal` removed (one `wa-term` per console); C: protocol 3, the two-way wire behind `term-wire.reply` (idle wire calls 20.8/s -> 1.6/s), reviewed by an independent worker; D declined with numbers; a followed node run draws its user line (switch `follow-user-line.off`). Phase 4 (turn events as a WIT stream) out of scope until it has a consumer |
| 3 | vault-one-owner | in progress: `change/vault-owner-1205c9`, [operator contract](../VAULT.md#masking-and-direct-file-import); broker migration and recovery outstanding | Victor's vision: one vault, shared across the fabric, values referenced by pointer and masked before any model; later post-quantum. After 1 and 2 |
| 4 | land-free | running | Victor 15/12 go: every top-level session lands its own proven branch, in parallel, with no operator and no lease; brief `docs/missions/land-free.md` |
| 5 | land-free-fleet | running | Victor 15/12: landings scale past one laptop - the land cap from the ledger, ordinary branches ride full trains, a peer proves with a signed record; brief `docs/missions/land-free-fleet.md` |
| 6 | change/wake-core | landed 16/12 (`3b00115cd`), brief `~/Work/missions/wake-core/brief.md` | Victor 16/12 "apply them all": wake W1 replace-by-key, W2 a session closes its own loop, W4 honest wake_list; evidence `wa turns` clusters T-f69146, T-a711c5, T-0581cd, T-080ebb, T-1c2185, T-1437d1, T-12a916 |
| 7 | change/wake-events | queued, brief `~/Work/missions/wake-events/brief.md` | W3 wake on operation settle + every_seconds alone, W5 probe sees `last`, can cancel, can back off; after 6 (same files) |
| 8 | change/wake-owner | queued, brief `~/Work/missions/wake-owner/brief.md` | W6 the selfloop component is the one owner of the wake rules, Lua a seam; after 7 |
| F9 | [factory-sibling](factory-sibling.md) | queued | Awaiting comparable production train: verify e511e39be |
| F10 | [factory-deferred](factory-deferred.md) | running (change/factory-deferred) | Accepted: durable benchmark rollout and production median/p90 |

Landed 13/12: change/turns-keeps-newest (harness-polish phase 1); change/mission-presence-other-uid (a reused pid no
longer blocks `mission.sh start`).

## Factory Hard + Omni Windows (21/12, coordinator a6c613a5)

[Acceptance and scope](factory-hard.md). Parallel branches have disjoint owners; landing and publication are coordinator-only.

| Work | State | Scope |
|---|---|---|
| Windows Bash prerequisite | landed bafe658e9 | #448, release and native proof outstanding |
| [fh-exact-target](fh-exact-target.md) | landed #449 d0cb4719e (1,003 focused checks) | P0: never drop an exact deploy target |
| [fh-windows-guest](fh-windows-guest.md) | landed #452 d824a91d1 (e16d107c0) | 73 client, 9 Bash, 17 tool checks in Linux PowerShell; native proof outstanding |
| Factory dependency closure | landed #450 ec93ead81 | require verified components before node publication |
| [omni-gate](omni-gate.md) | focused checks passed; requires all platform and bundle inputs | Check real renderer behavior, profile bytes, installer inventories and Windows ZIP test selection. |
| Retry reporting | landed #450 ec93ead81 | preserve prior stops; report step sum and elapsed separately |
| Factory status | landed #451 b0b5ccb91, replay matched | gate 296 s; published 668 s; cut 1524 s; local healthy 49 s; settled 64 s |
| [fh-cut-state](fh-cut-state.md) | landed #454 3d1673ed1 | #453 reverted for queue ancestry, corrected in #454. 3,996 focused checks including 19 queue checks. Original replay: 71 projected journals with stubbed probes (0/29 unfinished counted as released). |
| Speed board fixture | landed #455 fbfd9039a | Pinned the test core count, not the production guard. Main health green, 845 checks. |
| [omni-pty](omni-pty.md) | landed #509 ab2b7f6e1 | Compare completed turns on the real wa-term PTY; normal and delayed finish 20/20. |
| [omni-bundle](omni-bundle.md) | checked with #515 and #517 | Five web assets staged byte-for-byte. Windows rejects partial ZIPs and incomplete rollback copies and accepts legacy layouts. |
| Pinned request PTY | landed #469 1a956bb3e18b | Wait for the completed turn before comparing frames or shrinking the terminal. Linux PTY: 40/40 with normal and delayed stream completion. |
| Release admission | landed #457 4f2153464 | Exclusive writer, dry-run isolation and lost-reply protection. Main health green, 845 checks, 2 skipped. |
| [omni-win](omni-win.md) | verified with #511; ready for factory | Windows Terminal opt-in: 132 client and 30 upgrade fixtures on Linux. Native test pending. |
| Windows client reruns | landed #459 104f5b874 | 102 PowerShell fixtures on Linux, 82 channel checks. Not published or tested natively. |
| Latest installer coverage | landed #460 ed3f52ea8 | Compare GitHub's Windows installer digest with the target checkout bytes; unknown metadata is not a measured gap. Main health green, 845 checks, 2 skipped. Not published. |
| Lua-only host reuse | landed #461 dac5cb40e | Recompute cached manifest inputs before skipping a build. 121 focused checks, not published. |
| Lua release record | landed #467 e49d13bc0dd7 | Read paths and blobs from the target commit; reject incomplete listings and damaged manifests. 35 manifest and 58 signing-fixture checks. |
| [omni-mac](omni-mac.md) | verified with #511; ready for factory | Opt-in iTerm2 Dynamic Profile. Seven Linux-hosted tests; native Mac pending. |
| Deploy verification | landed #463 6574fd41d | Preserve verifier exit status and diagnostic target. Main health green, 843 passed, 2 skipped; tmp-cleanliness passed alone. |
| Deploy impact | landed #465 3d8720cee | Compare committed paths against compiled and shipped inputs before skipping a release or unpinned deploy. |
| [omni-face](omni-face.md) | in progress | Portable single-cell glyphs and palette; no host installation |
| [fh-signed-client](fh-signed-client.md) | landed #452 d824a91d1 (5bbd0fac4) | 82 channel checks incl. signed publisher-to-installer fixture, 35 Latest and 24 end-to-end checks; not published |
| Delivery record, differential release and deploy | pending | operation evidence, fault injection, impact selection, latency |
| [omni-render](omni-render.md) | rechecked after #513 timer failure | 304 native/WASI frames and delays, 4 snapshots, refused resize/restart, 286 native tests. Protocol v3 unchanged. |
| Windows terminal | landed #468 b732fdf54f40 | Timed raw input for idle opening, resize and Esc. 15 focused Linux tests and Windows x64 cross-check; native proof outstanding. |
| Native test loop | 0/10, test guest offline | clean Windows guests, legacy migration, benchmarks, iteration |
| [omni-tui](omni-tui.md) | landed #508 82890baf0 | Android compact opening; Omarchy desktop remains the reference. |
| [omni-surface](omni-surface.md) | wide opening fixed; renderer landed #516 | Opt-in WASM opening. Chromium passed on an isolated WA server. Native clients pending. |
