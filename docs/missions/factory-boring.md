# factory-boring: every friction of 13-14/12, made deterministic

Goal (Victor 14/12): a low-reasoning agent uses `wa factory` end to end with no friction, by following
ARCHITECTURE.md. Each item below is one thing that cost a session time on 13-14/12 (sessions d7026e19, 6ac85601).
Each has the symptom as it was measured, the deterministic fix (law 4: code > hook > test > trigger > prose), and
the row that proves it. One item, one landing; delete what an item supersedes in the same landing (law 21).

Status words: OPEN, DONE (landed, commit named), PARTIAL. "Done" means on main (law 21).

## A. The tree stays lean (law 21)

| # | symptom | deterministic fix | proven by |
|---|---|---|---|
| 1 | `docs/missions/QUEUE.md` said `vault-one` "done" for 25 days; none of its commits were on main | DONE (commit "factory-boring item 1: done means on main ..."): `scripts/mission.sh queue [file]` reads each row whose state starts with done/landed and refuses it unless its commits (or, naming none, its `change/<branch>`) are on `origin/main`; `mission.sh status` prints the refusals under the overview | `mission-queue-done` (`scripts/test-mission-queue-done.sh`: a fixture queue with done-but-unlanded rows fails; the real QUEUE.md is judged against HEAD) |
| 2 | superseded paths kept alive: `wa release cut` beside `wa factory release`, the dormant `onSubagentReturn` hook (retired 13/12, 397935a4a), old installers on peers | DONE (commit "factory-boring item 2: lean-tree ledger ..."): `scripts/test-orphan-tests.mjs` now covers every script in `scripts/` (sh/lua/py/ps1/js), every Lua module and `jobs/*.json`, and refuses a name `lua/core/retired.lua` retires on a code line outside it; 8 dead scripts deleted, 2 live hints that named a retired spelling fixed. Old installers on peers are outside the tree (item 23) | `orphan-tests` (fast row) |

## B. The factory doors say what is true

| # | symptom | deterministic fix | proven by |
|---|---|---|---|
| 3 | `wa factory release` printed "cut refused" with no reason (factory_door.lua:378 keeps only `release:` lines) | the door passes the inner command's last refusal line into its facts whenever the inner command exits non-zero | row: an inner refusal is printed |
| 4 | `wa factory status` said "last green 0557bf149" while `main-health.json` said red and the release door refused | one reader of the health record (law 17): status, next and release read the same function | row: a red record is red on all three |
| 5 | health.log said 0557bf149 green (flaky not counted) at 12:26Z; `main-health.json` kept the red of 12:22Z | health writes its final verdict to the record in the same step that logs it | row: the record equals the last logged verdict |
| 6 | `wa factory land`/`--approve` said "the lane lands it next" while the lane was STOPPED (missed for 12 min) | land and approve print `lane STOPPED since ... (#N); clear: lane-owner.mjs clear` when stopped | row |
| 7 | after a Lua-only release, `wa factory next` still said `wa factory release` | next recognises a published Lua-only release and names `wa factory deploy` | row |
| 8 | the door's hints quote "450-700 s (07/12)" / "7-13 min (07/12)"; real today: proofs 600-1500 s, health 36 min | hints quote the current measured median from the ledger | row: hint text comes from the ledger |
| 9 | approving a proven branch: the tip is "reviewed commit + merge of main" and nothing says so | the approval prompt states "tip = <commit> + merge of main, no other change" when that is the case | row |
| 10 | `wa factory land` from a managed operation answered "session unknown" | the operation supervisor exports the calling session id; land reads it | row |
| 11 | `wa factory release` started a needless cut of an index-only tip when asked before a landing finished | release refuses a tip whose code equals the last release (index-only commits) and names the last release | row |

## C. Proofs are reproducible

| # | symptom | deterministic fix | proven by |
|---|---|---|---|
| 12 | `--again` graded a binary from another tree (`not_this_tree`): fast.sh's cargo test rows rebuild `release/wa` unstamped | DONE (commit "factory-boring 12"): every cargo build/test of fast.sh in the run's target dir goes through `fast_binary_stamped` (scripts/lib/fast-binary.sh, the one owner of the stamp, also used by the run's own build); the mtime rule that called an unstamped binary fresh is deleted | `test-fast-binary.mjs` scenario 12 (lint of fast.sh + stamp env + unstamped verdict) |
| 13 | kept main build lacked `wa-operations-supervisor`; every host.exec failed with an empty `worktree_add_failed` | DONE 597d418c9 (kept build carries it, M.git names `exec_failed`); extend: a kept build is checked against the full companion list | `test-fast-binary.mjs` |
| 14 | flaky timing rows: `nodes-probe-not-attached` (probe_pending ~625 ms), subagent `session_row` race (row written after waiters wake, subagents.rs:1453), vault latency p95 under disk load | PARTIAL (commit "factory-boring 14"): session_row - settle_view, pause_view and the spawn-failure path write the row BEFORE the task table is let go (an await re-reads the table every 50 ms, so "before notify" after `drop(tasks)` was not before the waiters); nodes-probe-not-attached - the cause is timing of a process start (the probe child is a whole `wa`: 354-781 ms at load ~30, 14/12) against two 0.5 s asks, so call2 now joins the child and waits for it, bounded at 19 s under the 20 s relay hold; vault: DONE d79f84ef7. OPEN: "a flaky row has an owner and a fix date" and a gate that runs timing rows 20x | `session_row::under_a_slow_ledger_every_await_finds_its_row_settled` (20 children, a 120 ms ledger: red at round 0 before the fix); `test-nodes-probe-not-attached.sh` |
| 15 | `WA_FAST_ROWS=<file>` refuses shell checks (`unknown_row`, `empty_request`) | DONE (commit "factory-boring 15"): `wa_fast_request_split` (scripts/lib/fast-rows.sh) splits the request into Lua rows and checks (a check name, or the check's script path; a file or the names themselves); checks with no row run ALONE (no Lua row, no rust crate, no other check); an unknown name is still refused by name | `test-fast-rows.sh` (item-15 cases) |
| 16 | the landing train never fired (#177/#178 one at a time) | DONE 2e204fafc (runner hands over the whole train); keep: each landing logs its train decision | `test-landing-queue-train.mjs` |
| 17 | a 20 GB child scratch pushed the disk over the 85% cap; four rows went red at the door | PARTIAL (commit "factory-boring 17"): `wa clean` already judged `<root>/tmp` by retention; the scratch OUTSIDE it - `<home>/.wa-scratch`, where scratch-home.sh puts every row and fast-run home of a tree inside the store - is now a `scratch` group judged by the same rule (age, pin, in use, symlink) and never while a live run holds its `lock` (the wa_scratch_live question). OPEN: per-child disk budget; `session_worktree` release reclaiming scratch - it refuses untracked AND ignored files on purpose (evidence preservation, lua/core/workspaces.lua) and its row `test-workspace-release.lua` is excluded from the fast path as broken (`no such table: sessions`), so the change needs a decision (ignored only, or untracked too) and a live row first | `wa-disk` `the_scratch_root_beside_the_store_is_reclaimed_by_the_same_retention` |

## D. Install and update are boring

| # | symptom | deterministic fix | proven by |
|---|---|---|---|
| 18 | `wa update --detach` printed nothing for a 14-19 min backup; wrapped in `timeout` it died and "queued nothing" | update prints one line per phase (backup store N of M, queued request <id>); exits non-zero when nothing was queued | row |
| 19 | the install waited on the session that asked for it (a following operation, then the session's own wakes): "busy ... names no holder" | the idle check names the holder (session, operation, child) and does not count an operation that is following this deploy; a requesting session's wakes pause until the deploy settles | row |
| 20 | children paused for a deploy were never resumed after `wa serve` restarted | the node checks deploy-paused runs after a restart: resume, or mark "resume lost" by name | row: restart with a paused child resumes it |
| 21 | `sentinel/failed/<id>.json` said "nothing was installed"; the cause was 20,000 lines down in deploy.out | the sentinel copies the deploy's final `deploy: ... failed` line into the failed record | row |
| 22 | a release cut runs the INSTALLED binary's embedded Lua, so a fix to the cut needs a release + install before it works | the cut warns when the installed binary is older than the release code it runs, and names the order | row |
| 23 | nextcloud's 21/11 installer swapped in v0.1.19 without `wa-operations-supervisor`; the peer went offline | DONE 597d418c9 (the release ships its own installer kit; old installers hand off). Add: upgrade.sh refuses to swap when a manifest member is missing beside the candidate | `test-release-install-target-installer.sh` + a new row |
| 24 | an install's build dir vanished mid-build (proof/cut race) | DONE (the door waits for a cut); add: deploy and clean never delete a held build dir | row |

## E. The agent's tools do not surprise it

| # | symptom | deterministic fix | proven by |
|---|---|---|---|
| 25 | host.exec clipped stdout at ~24.7 KB and callers parsed the clip ("not JSON") | DONE in land.lua/bash_changes.lua (1bb3cf928); generalise: one `full_stdout` helper, a lint refuses parsing `.stdout` of a document without it | lint row |
| 26 | hints say `wait("op-...")` but code mode has no `tools.wait` | every backgrounded hint names `tools.operation({action:"await", id})` | row |
| 27 | `bash` rejects `timeout_ms` (takes `timeout_seconds`); code-mode `setTimeout` returns without sleeping | one argument name across tools; `setTimeout` sleeps or refuses by name | rows |
| 28 | a script that starts a subagent may make no other effect (`codemode_after_last`) | document it where code mode is introduced, or allow independent calls | row |
| 29 | `node_update` is direct-call only; a code-mode session has no direct channel | give code-mode sessions a supported request path for direct calls (with the operator gate) | row |
| 30 | `notes_read` returns `text`; reading `content` and writing back wiped the notes | `notes_write` refuses to replace non-empty notes with an empty body | row |
| 31 | settled timer calls (`sleep`) wake the session; the re-arm prompt names `wake_cancel` but only `wa session end` stops a finished loop; a session waiting on the operator is forced to poll | no wake for a call nobody waits on; the re-arm prompt names `wa session end`; a session can mark itself "waiting on operator" | rows |
| 32 | path guard refuses deleting scratch in the session's own worktree (4 children on 13-14/12) | a session may delete untracked paths inside its own allocated worktree | row |

## F. Children are easy to drive

| # | symptom | deterministic fix | proven by |
|---|---|---|---|
| 33 | a replacement child cannot be bound to its predecessor's worktree | `subagent start` takes `worktree`/`continue_from` | row |
| 34 | `message` to a settled child answered `unknown_subagent`; `steer` of a running worker answered `worker_followup_requires_report` (three restarts on 14/12) | message reaches a reported child; steer appends a requirement to a running worker | rows |
| 35 | the orchestration-worker brief says push/prove; a child may do neither (lane policy, build lock) | the profile's brief states: commit locally, hand off, no push, no build lock, how to run one check | row: the profile text |

## G. Fleet and vault have a fallback

| # | symptom | deterministic fix | proven by |
|---|---|---|---|
| 36 | no SSH route to a peer whose node was down | DONE 551eebdb0 (`wa ssh`, PQ fleet recovery); OPEN: master-to-master sync of fleet entries; enroll every node | `test-fleet-ssh.sh` |
| 37 | the vault's root key was keyring-only; a reboot locked it (`sealed_blob_refused`, unexplained) | IN PROGRESS: durable slots (tpm2, passphrase, recovery code), `vault_locked_after_reboot` by name | the slot rows |
| 38 | `nodes` listed peers as gone with no reason; the cause (DNS EAI_AGAIN) was only in the wa-serve journal | DONE (commit "factory-boring item 38: wa nodes and the nodes tool name the relay's last detach ..."): the relay client writes each attach/detach to `relay-link.json` beside the node key; `wa nodes` and the nodes tool answer `relay` {missing, state, since, reason, last detach} whenever a peer is offline, none is listed or the roster read failed | `scripts/test-nodes-relay-detach.lua` + `relay_client::tests::link_record_keeps_the_last_detach_across_an_attach` |

## H. Rules for the agent (until the code above makes them impossible)

These were the session's own mistakes; each is a rule until its item above lands:

- Never wrap `wa update --detach` in `timeout` (the backup takes 14-19 min) - item 18.
- Never follow an install from a turn or an operation; after asking, end the turn - item 19.
- Confirm a landing is on main AND the lane is not STOPPED before asking for a release - items 6, 11.
- Never `pkill -f` a pattern that appears in your own command line.
- Never start a binary to read its version unless it documents `--version`; a server will start.
- Before running an old installer against a new release, compare the release manifest's members with what that installer copies - item 23.
- Done criteria include the operator's latest stated priority, not only the inherited goal.
- `notes_read` body is `text` - item 30.
