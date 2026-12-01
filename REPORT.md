# release-cuts-a-named-commit — ITEM 3 READY e655ec5344695ceaff5b62b14efc2d48b7eafab3

**ITEM 3 READY e655ec5344695ceaff5b62b14efc2d48b7eafab3** — one commit, alone, on `origin/main`
(1ec07fec7190): "release: the gate keeps factory health's verdict for the same tree, and only when its reds
are named". Branch `change/release-cuts-a-named-commit` (the commit is also the head of `item3-only`). Not pushed.

Acting on **amendment 2026-12-01T17:04:06Z from the planner** (item 3 first, alone, own commit, then stop and
report before items 2 and 4). No other amendment reached this session.

Items 2 and 4 are already written and verified and sit ON TOP of this sha as the next commit on the branch
(`change/release-cuts-a-named-commit`, not pushed): **land the sha above, not the branch tip.** They are held
until item 3 has landed, as the amendment asks.

## Why this sha unblocks today's cut (measured, not argued)

`release-20261201T155821Z-ee32cb7b` stopped at its gate after 50 min on `fast-skip-count`: a row that is
deterministically red in the tree being cut, which health had WAVED THROUGH. The real log on this node, for the
commit the cut names (644df553c598, tree bf955eb113532d6befc69d2b8058d4105d1dffa3):

```
2026-12-01T15:08:30Z factory-health: factory-locks: flaky (alone 0/0), not acted on and not blocking green
2026-12-01T15:13:13Z factory-health: fast-skip-count: flaky (alone 0/0), not acted on and not blocking green
2026-12-01T15:13:14Z factory-health: 644df553c598 judged: 0 reverted, 0 not reverted, 2 flaky, 0 blocking green
```

`M.health_gate_keep` run against that real log (a read-only row, no cut, no journal written) answers:

```
KEPT 644df553c598e933c6f819d32d947149106bd6ba
verdict: 2026-12-01T15:13:14Z factory-health: 644df553c598 judged: 0 reverted, 0 not reverted, 2 flaky, 0 blocking green
why: 2 full-run red(s) behind the verdict, waved through by a 0-row confirm and each named in
     …/scripts/factory-health-allow.txt: factory-locks (alone 0/0), fast-skip-count (alone 0/0)
reds: 2 hole=true
```

So a `--resume` of that run keeps the gate instead of re-running ~20-35 min of suite. (The resume itself was NOT
run here: never run a real cut.)

## The amendment's requirements, one by one

1. **Same TREE SHA, not the commit.** `M.commit_tree` asks git for `<commit>^{tree}` and `M.health_gate_keep`
   accepts a verdict only when that tree object equals `journal.tree_sha` - the tree the cut ships. Two commits
   with one tree are one content (01/12's case: health judged 644df553, main had moved to a merge of the same
   content). A mismatch refuses the keep and says both trees, by name.
2. **The verdict line says "0 blocking green".** `M.health_is_green` accepts nothing else; the LAST judgement
   per commit wins (`M.health_verdict`).
3. **A verdict resting on a 0-row confirm is not accepted by itself.** `M.health_run_reds` reads the log section
   of the run behind that verdict (between two verdicts, starting at the run's own `measuring` line) and collects
   every `<row>: flaky (alone a/b)`. If any red was confirmed with `b = 0` (`hole`), EVERY full-run red of that
   run must be named in `scripts/factory-health-allow.txt`; a red the file does not name REFUSES the keep, by
   name. The reds, how each was confirmed, the hole and the allow-list path go into `journal.gate_health`
   (`reds`, `hole`, `allow_file`, `why`) and into the gate step's detail:
   `kept from factory health: 644df553c598 judged '0 blocking green' on tree bf955eb11353 (N check(s) not re-run);
   2 full-run red(s) behind the verdict, waved through by a 0-row confirm and each named in
   scripts/factory-health-allow.txt: factory-locks (alone 0/0), fast-skip-count (alone 0/0)`.
   The allow-list is a file in the repository, one row per line with its reason, read from (a) the tree being
   released, (b) the run's checkout, (c) the Lua the lane itself runs (`WASM_AGENT_LUA_ROOT`) - the last one is
   what lets 01/12's tree (which predates the file) be judged by the lane's own code. Today it names exactly the
   two rows the log above shows, each with why it may be red.
4. **`--gate-full` forces the old behaviour.** It sets `gate_full` + `full`, so the keep is skipped, the whole gate
   and every check run, the flag is a start key (a resume keeps its intent), and the gate evidence says
   `gate: health's verdict is NOT kept: --gate-full asks for the gate itself`. `--full` and `--checks` also skip
   the keep and say which one did.
5. **Rows that fail on the base - measured, not claimed.** `scripts/test-release-gate-keeps-health.lua` (54
   checks) run against a detached worktree of the base (`git worktree add --detach … 1ec07fec7`, the row and the
   allow-list copied in, `WASM_AGENT_LUA_ROOT` pointing there) answers:
   `FAIL land.lua answers health_gate_keep` / `release-gate-keeps-health: 1 checks, 1 failed` / exit 1. Every
   assertion below that first one pins the behaviour this commit adds.
6. **Class fix.** One owner for the decision (`M.health_gate_keep`), one for the log (`M.health_log`), one for the
   reds (`M.health_run_reds`), one for the allow-list (`M.health_allow_text`/`health_allow_list`), one wording
   (`M.health_keep_text`) - the gate, the journal and the rows all read those, so a second place cannot disagree
   with them.

## Rows (this sha, this node)

| row | checks | what it pins |
| --- | --- | --- |
| `scripts/test-release-gate-keeps-health.lua` (new) | 54 | the readers (last verdict wins, green means '0 blocking green', commit tree); the keep for the judged commit and for another commit on the same tree; refusals by name (red, unjudged, no tree, empty log); **the reds of the run, only that run's**; the 0-row-confirm rule (allow-listed => kept with the reds; one name missing => refused by name; no file anywhere => refused); a red confirmed by a real run needs no entry; the lane-root fallback; `impl.gate` recording the keep with NO check run; `--gate-full` running the gate and recording no keep; the CLI flag, the start key and the shipped allow-list |
| `scripts/test-release-cut-commit.lua` | 10 | item 1 still holds; its start-key assertion now reads the list instead of pinning the exact line (`--gate-full` sits beside `--commit` in it) |
| `scripts/test-land-gate-rows.lua` | 82 | the gate's rows, identity and history are unchanged for a landing |

Run: `WASM_AGENT_HOME=<scratch> WASM_AGENT_LUA_ROOT=<this tree> WA_SCRIPT=scripts/<row>.lua wa --db <scratch>/w.db`.
`bash scripts/sync-prompt-docs.sh --check` → `ok (4 blocks current)`.

**Pre-existing, not mine:** `luac -p lua/core/land.lua` fails on the BASE too
(`attempt to assign to const variable 'path'`, line 1462): the file assigns to a `for` variable, which Lua 5.4
rejects and the node's runtime Lua accepts. So `luac -p` is not a syntax check here; the rows are.

## What this sha does NOT do

- It does not run a gate, a cut, a sign, a publish or a deploy: nothing here was exercised against a real release.
- It does not change what health measures; it changes what a RELEASE will accept from it, and it makes the
  acceptance conditional and visible.
- It leaves items 2 (the cut in the lane's own unit) and 4 (go -> published + the install proof) to the commit on
  top, as instructed; they were verified but are not part of this sha.
- `factory-locks` and `fast-skip-count` are allowed to be red behind a green verdict **on purpose** - that is the
  planner's decision for today, written down in `scripts/factory-health-allow.txt` with a reason each. If either
  must block again, delete its line and the next cut's gate will run (refused by name, with the row printed).
