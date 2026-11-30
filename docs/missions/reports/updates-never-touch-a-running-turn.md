# updates-never-touch-a-running-turn - first report: measurements, then the slice order

Round: 24/11, report-only. This branch (change/updates-never-touch-a-running-turn) holds no
commit of its own yet and sits on origin/main 5bb28d8a, 0 commits ahead: no product change.
Every number below was measured on this machine (avell, 16 cores) or read read-only on work; where a number could not be measured it says so. Nothing here was inferred from
the brief: the brief's numbers are re-measured in section 6, and four of them were wrong.

## 0. What was done

Read (no writes): the install path (scripts/deploy.sh, scripts/lib/node-binaries.sh,
scripts/publish-node-binaries.sh, lua/core/land.lua, scripts/landing-queue.mjs), the pause path
(lua/core/deploy_pause.lua), the ledger's schema rule (lua/core/memory.lua), the landing log
(~/Work/missions/_quick/landings.jsonl), the sentinel's install records
(~/.wasm-agent/sentinel/deploy.out, done/, failed/), the version surface of the install
(~/.local/bin), and - as the orchestrator authorised in this round, read-only - work's build status,
build logs and sentinel output through one peer bash call each.

Two scratch experiments, both under /tmp with their own HOME, no fleet call, nothing installed:
E1 a pointer switch with a node running (section 3.2), E2 two versions on one home and one ledger
(section 3.4). Both processes were started by me and killed by me (PIDs from the script).

Measured read-only on the live node: wa update --check, wa update --rollback (a refusal), the CLI
help of serve and update, one HTTPS GET of a release asset (no fleet call).

## 1. What an install costs today (seconds per phase)

The installer prints one line per phase (deploy: [phase] <name> <s>s). Over the whole log
(112 installs that built from source) and today's 21 install units:

    phase        today (6 real builds)   median over 112 source builds
    preflight    1.5 - 1.7                1.5
    fetching     12.2 - 15.3 + 0.1-0.7    (two steps: tree fetch, cargo fetch)
    compiling    207.8 - 369.0           207.95   (max 563.4)
    proving      0.9 - 1.8                1.0
    installing   16.9 - 20.8              17.3
    phase sum    240 - 410                235.9    (max 563.4)

Today: 21 install units (first 1795495003 = 01:36 local, last 1795534955 = 12:42), 20 attempts for 17
landings, 83 published-binary lookups in the log so far, 79 of them ending in "nothing is published
for this commit". Six of today's units did a real build (240-410 s of phases each); the rest reused a
recent build root (compile 1.4-3.6 s) and still paid 17-21 s of installing.

Landing time on this laptop (from ~/Work/missions/_quick/landings.jsonl, today, by the kind the
landing itself recorded): scripts 3, 3, 5, 10 s; lua 39, 49, 395, 649 s; rust 239, 248, 249, 258,
279, 289, 329, 409 s. So "approved -> installed on this laptop" for a rust landing is land
(239-409 s) + install (240-410 s) = 8 to 14 minutes, and the install half is entirely the build.

The same install when a published binary exists is 13.4-21.7 s of phases (four installs on 22/11
that took the prebuilt path: preflight 1.5-1.8, fetching 10.1-17.9, proving 1.8-2.0) instead of
235.9 s median: the build phase is 11 to 18 times the whole download-and-verify it replaces, and the
upgrade (stop, swap, start) that follows is identical in both cases. Download cost measured here:
54,689,480 B (the wa x86_64 asset of node-2104a4d88a37) in 3.74 s = 14.6 MB/s. Local byte work is
not the cost: cp 79 MB = 25 ms, sha256 of 79 MB = 47 ms, atomic symlink rename = 1.7 ms.

On work (4 cores, 15.8 GB, / at 76%, read-only through three peer bash calls): Victor's update
started 1795534134 (15:28:54Z), did preflight 2.9 s, fetching 12.7 + 4.4 s, then a build that ended
with

    deploy: compiled 0 + 60 crate(s) (logs in /home/agent/.wasm-agent/build-logs)
    deploy: no built binary at /home/agent/.wasm-agent/build/target/deploy-5bb28d8a1f51/release/wa
    --- deploy pid 2938196 exited with exit status: 1 after 361.4s

361 s spent, nothing installed. wa-sentinel in the same run built fine ("Finished release profile in
5m 40s"); wa-host.log has zero error lines and the release directory holds only .cargo-*-lock files,
so the build was cut off rather than refused - WHY is not determined, and until it is, work cannot
install from source at all. This is the case the published binary exists for, and it is also the
reason an artifact must be verified before it is trusted (section 3.1).

Memory and startup, measured (section 3.4's experiment): one node start to a 200 on /health = 793 ms,
RSS 140 MB.

## 2. Do the per-landing binaries exist? No: 0 of 21 today, 0 of 147 since 21/11

    landings since 21/11 00:00 (git log origin/main, land-quick merges): 147
    of those with a node-<sha12> release:                                  0
    landings today:                                                        17  (21 install units)
    of those with a node-<sha12> release:                                   0
    node-* releases on the repo:                                           95, newest node-2104a4d88a37
                                                                           (2026-11-23T08:50:05Z)

Every install in the log asked, and the answer is the same every time:

    deploy: looking for a published binary for 5bb28d8a (x86_64-unknown-linux-gnu)
    deploy: binary: node_release_unavailable: no prebuilt for x86_64-unknown-linux-gnu at
            node-5bb28d8a1f51 (node_release_unreachable: node-5bb28d8a1f51/node-5bb28d8a1f51.manifest)
    deploy: binary: node_release_unavailable: none of the newest 14 published releases was built from
            the compiled inputs of 5bb28d8a1f51 (compiled_inputs=ef74ceb8...) for
            x86_64-unknown-linux-gnu
    deploy: no published binary for this commit; building this tree (disk floor ok)

Why: the publisher is wired into two doors and neither is the one in use.
- scripts/landing-queue.mjs:114 runs "scripts/publish-node-binaries.sh --ensure --publish --target
  aarch64-unknown-linux-gnu --target x86_64-unknown-linux-gnu --commit <tip>" after the merge is
  pushed and read back, with RELEASE_TIMEOUT_MS = 45 min, and records published/covered/failed per
  target in its queue row (:103, :112-135).
- lua/core/land.lua:3170 runs the same publisher (WA_RELEASE_SIGN_DEFER=1) as the release
  "artifacts" step and refuses the landing if the manifest is missing (:3178-3185).
- The door that produced all 21 of today's commits is ~/Work/missions/land-quick.sh, and its own
  header says what it does not do: "It never signs, publishes or deploys to another node - a release
  does that" (line 14). Its rows land as "land-quick: merge change/x". So a landing is fast and
  installable-as-a-commit, and the artifact that would make installing it cheap is never made - the
  node builds instead, on every node, every time (measured above: 236 s median here, 361 s to
  failure on work).

That is the whole of slice (a): the download half already works (four installs on 22/11 installed
from node-7ddbfa98036a, node-bfad4f8fbe59, node-eae9a3a98e5d and cached them under
~/.local/bin/node-binaries/<sha12>/<triple>). What is missing is (i) a published file per landing,
and (ii) the guard that a node NEVER silently builds when the artifact was expected. Today the
fallback to building is silent: it costs minutes and says nothing until it fails.

## 3. What the published-binary lookup needs (scripts/lib/node-binaries.sh)

The scheme is complete and documented in the file's header (:17-24, :31-35). A node needs, for its
own commit and target triple:

1. release tag node-<first 12 hex of the source commit>, first published with --latest=false
   (measured on node-2104a4d88a37: 7 assets - node-<sha12>.manifest 813 B, SHA256SUMS 541 B,
   SHA256SUMS.sig 278 B, wa-<triple>-<sha12>, wa-sentinel-<triple>-<sha12> for x86_64 and aarch64);
2. the manifest row for the triple: <triple> <wa sha256> <wa bytes> <sentinel sha256> <sentinel
   bytes>, plus source_commit and compiled_inputs=<sha256>;
3. SHA256SUMS signed by the release key, verified by scripts/lib/release-signing.sh before anything
   is cached or staged (the lib sources it itself, :44-52);
4. the bytes must match sha256 AND size, and source_commit must equal the node's 40-hex HEAD; a
   mismatch is node_hash_mismatch, a refusal, never a fallback;
5. the only fallback is the digest rule (:31): when no release names this commit, a release whose
   compiled_inputs digest equals the digest of this commit's compiled inputs is accepted - that is
   what makes a Lua- or docs-only landing need no binary of its own. Measured today: it searched
   "the newest 14 published releases" and gave up (the rust/ of the last two days is not in any of
   them), so the rule did not help - see the decision in section 5.2.

So the artifact to publish per landing is exactly what publish-node-binaries.sh already produces,
and the one thing that has to change is the trigger (who runs it, on which landing) plus the
honesty of the fallback (a named refusal when the artifact was expected and is absent).

## 4. The design answers, one measurement at a time

### 4.1 Download, never build on the node
Cost of the download path measured: 13.4-21.7 s of installer phases versus 207.8-369.0 s of
compiling today, 3.74 s for the 54.7 MB asset on this link, and 11-18x on the dominant phase. The
one thing that must not be negotiable is order: sha256 and signature before anything changes. Today
that order holds (node-binaries.sh verifies the manifest row and the signed SHA256SUMS before the
cache write; deploy.sh installs only from the verified cache dir). What does not hold is "never build
on the node": every install today built because nothing was published, and on work that build failed
after 361 s.

### 4.2 Versions side by side
Not present today. The install is one path (~/.local/bin/wa, 79,400,744 B) overwritten in place, with
the record in installed.txt and a copy kept in rollback/ (84 MB) and in wa.prev-*/wa.pre-* - 44 of
those copies, 1.4 GB, no retention. There is no ~/.wasm-agent/versions.

Measured (E1, /tmp prototype, two version dirs A=v53bb69b1 B=v5bb28d8a, "current" a symlink):

    pointer switch (ln -s + mv -T):            1663 us
    a node started from current, ready on /health: 793 ms, RSS 140 MB
    a node already running from a version dir:   unaffected by the switch (kept answering)
    a start after the switch:                    the new version

So the switch itself is free and rollback is the same move in the same direction: 1.7 ms, no copy, no
reinstall. The pause and the build are what cost minutes, not the swap of a pointer.

### 4.3 The node pulls
Today the mechanism exists in two halves and neither is a pull.
- lua/core/remote_update.lua: a signed master request (capability "update") moves a peer's tree to a
  landed commit and hands the install to the peer's own sentinel (request deploy). The master keeps
  the record id and carries the notice on its own loop (node_update schedules one self-wake, status
  hands the outcome over once). Measured limitation named in the brief and confirmed in the failing
  records today: the request dies in the relay's budget (failed/1795517588: "the installer ended and
  nothing was installed ... re-queued automatically once"). The peer's own time is not the problem;
  the master's waiting is.
- lua/core/update.lua: /update writes ONE deploy request into the local sentinel box and answers
  "queued", never "updated" (:1-24). It refuses without a verified watcher.

What is missing for "the coordinator announces, the node pulls": an idempotent announce the node can
read on its own schedule (small, signed, keyed by id) and a node-side tick that acts on it. Both
exist as primitives (signed request, selfloop tick, sentinel request), but there is no announce store
and no "I have version X, is it for me" question. Slice (d) after the cut.

### 4.4 No turn is paused - and the measured blocker
The pause is real and it is the mechanism that exists today: lua/core/deploy_pause.lua:1-23 (the
installer writes deploy-pending.json with a bound, each turn asks at a step boundary, pauses after
the current step, checkpoints its notes, schedules ONE wake and ends the turn cleanly; 115 "asked
every running turn to pause" lines in the install log). Sessions paused today, from
~/.wasm-agent/deploy-paused (one file per session, named by session id): 8, at 07:11 (x2), 07:17,
07:40, 08:11, 09:27, 11:03, 11:40, 12:20 - source "install" on 5 of them with to:"unknown", source
"request" on 3. The directory only holds the current cycle (all files are from today), so the 3-day
count the brief asks for cannot be measured from it; that is a gap in the store, not a zero.

The pause is also the fragile part, measured today: 9c3a388f reverted r8a3 because on its build no
self-wake fired, "so nothing paused comes back" - i.e. the resume depends on the wake machinery, and
when the wake is broken a paused turn is a lost turn. Fable's r8a work today (selfloop-no-starve,
deploy-hold) is exactly the repair of that dependency.

The two-version half of "no turn is paused" hits one hard, measured refusal (E2):

    $ versions/A/wa serve --port 8891 ... (running)
    $ versions/B/wa serve --port 8893 ... (same HOME, same --db)
    [serve] run journal initialization failed: run_journal_already_owned: database is locked
    -> never answered /health in 60 s

So today a home has exactly ONE node owner: the run journal takes an owner and a second process
refuses rather than sharing. Also, the port is a singleton: one process binds 8799 (the user unit
wa-serve.service, Restart=always, ExecStart=... wa serve --port 8799 --client-port 8800). Side-by-side
therefore needs two decisions that are not cosmetic:
- the run journal (and the ops/wake ownership it protects) must be either per-version, or handed
  over - "one owner at a time, handed over, never both" - which is the safe design, and it is a
  change in that ownership code, not in the installer;
- the port must be fronted (a stable listener that hands connections to the current version) or
  drained (old stops accepting, new binds). A front is one more process to keep alive and is the
  only shape in which "new turns go to the new version, running turns finish on the old" is true at
  the same time.

### 4.5 Two versions on one ledger
The ledger already has the rule that makes this answerable: lua/core/memory.lua:385 declares
SCHEMA_VERSION = 1, and :397 refuses to open a database a newer binary has migrated
("database_newer_than_binary: schema %d, this binary knows %d"). That is right for a swap and unsafe
for an overlap: if the new version migrates forward while the old is still serving, the old version's
every NEW interpreter (a CLI wa, a script, a tool child) refuses for the length of the overlap - the
running process keeps its connection, but a node whose CLI cannot run is not a node in the middle of a
turn. The migration rule for the overlap therefore has to be: ADDITIVE ONLY while the old version is
alive (create table / add column with a default / add index; no rename, no drop, no type change, no
new NOT NULL without a default), and a landing that needs a breaking migration must wait for the
drain. The check that refuses an unsafe one is a gate row that compares the two versions' schema.sql
and user_version and names the unsafe statement - it does not exist today, and it is the cheap part
of slice (d).

Measured memory with two versions up: 140 MB RSS each, so 280 MB during the overlap (this node has
15.8 GB; work has 15.8 GB too, of which 7.3 GB is in use - so the overlap itself is affordable
there, unlike a 361 s build).

### 4.6 Queues, claims and wakes during the overlap
Owned today by the run journal (the refusal in 4.4 proves it), plus jobs.db and the sentinel box on
the same home. This is the same single-owner question as 4.4 and gets the same answer: hand over,
never both. What must not happen is a second owner that also ticks: selfloop.tick + the wake store
+ claims on one ledger with two tickers is exactly the "stacked wakes" failure the brief describes.

### 4.7 An operation started by the old version that outlives it
Measured from this session's own operations: each is written under ~/.wasm-agent/operations/<id>/
with owner, owner_boot, process group and containment "posix_process_group" - the child group dies
with the process. So an operation cannot be inherited by the next version; the old version must
finish or cancel its operations before it exits, and the drain bound is what enforces it. Today the
installer instead waits for idle (bound 1800 s in the deploy path; UA deploy-pending bound 900 s by
default, deploy_pause.lua:26-30), which is the pause path this mission removes.

### 4.8 How long the old version may linger
Not measured, because nothing lingers today: the swap is stop-then-start inside the install phase
(16.9-20.8 s), so the old version is gone before the new one answers. The bound that exists is the
idle wait (1800 s) and the pause bound (900 s). With side-by-side the natural bound is "the longest
turn the operator accepts to lose" - and the design should refuse to start the new version's migrations
until the old has drained, rather than kill it at the bound.

### 4.9 What the workers' build becomes
With 4.2 + 4.4 a worker session is a session started from a version directory, and the workers'
pointer is one more symlink next to "current" ("workers" -> versions/N). Today the same effect costs
a separate node, which is what workers-run-on-their-own-node asked for; the brief's batch rule
(workers run on N, write what-hurt notes, the worthy ones are fixed and landed, then the pointer moves
to N+1) carries over unchanged. What is NOT answered here and still needs its own answer: (i) the
worker BOUNDARY - what a worker session may reach (live state, fleet keys, factory scripts), where
worker-write-guard is the tool-level wall and the version directory gives no separation at all: a
worker on the same home has the same vault and the same keys; (ii) where factory build output lives so
retention covers it - today ~/.wasm-agent/build/target/deploy-<sha12> per commit, no retention, and
1.4 GB of wa.prev copies in ~/.local/bin.

## 5. Slices (a/c per the orchestrator, then the post-cut order)

Each slice is written so it works the day it lands, and each names the check that can fail.

(a) A PUBLISHED FILE PER LANDING - prove and harden (the file is now published by hand, per the
    orchestrator, first one 5bb28d8a). Work:
    a1. land-quick.sh publishes: after the push is read back, run
        publish-node-binaries.sh --ensure --publish --target aarch64-... --target x86_64-... --commit
        <tip> exactly as scripts/landing-queue.mjs:114 does, with the same 45 min bound, the same
        "never fail the landing" rule and the outcome recorded in the landing row (extend
        ~/Work/missions/_quick/landings.jsonl with release:published|covered|failed:<why>). The
        script currently says it never publishes (line 14); that sentence and the code change
        together, and the sentence is the honest record of the behaviour before it.
    a2. The node refuses to build when the artifact was expected: WA_DEPLOY_PREBUILT_ONLY=1 already
        produces a named refusal (deploy.sh:1059, no_prebuilt_binary). The hardening is to make that
        the default for a landing-triggered install, so a missing artifact is one line and no 361 s
        mystery on work.
    a3. Prove the download path on a scratch node (own HOME, own port, no fleet): publish, then
        install that commit with the prebuilt-only flag, and measure the same phase table as section
        1 on that scratch node. This is E1's shape with a real artifact.
    a4. Prove the guard: a tampered byte, a wrong size, an unsigned SHA256SUMS and a manifest whose
        source_commit is not this HEAD are each a refusal with a name, before anything is written.
(b) wa update FOLLOWS BY ITSELF. wa update --check today compares installed vs origin/main (measured:
    2.26 s end to end, and it says "installed 5bb28d8a is origin/main; nothing to update"). The
    missing half is (i) the question "is there a published artifact for the commit I am on, and for
    the commit I am behind by" answered locally, and (ii) the trigger: a node-side tick that acts on
    an announcement instead of waiting for a master's request (4.3). Part (i) is small and testable
    with no network beyond the release list; part (ii) is slice (c) of the brief's own order
    (pull + announce) and should stay after the cut.
(c) --land SPELLING. "wa update --land <sha>" does not exist: zero occurrences of --land in
    lua/core/update.lua or lua/core/cli_help.lua (measured by rg). It is the spelling that installs a
    named landed commit from its published file without a tree sync - which is exactly what the
    orchestrator used to prove slice (a). The verb has to refuse (a) a commit that is not an ancestor
    of origin/main, (b) a commit with no published file for this triple, (c) a target the pin store
    refuses, each by name.

Then, after the cut and Fable's decision, in this order: version folders + pointer + rollback (4.2,
measured 1.7 ms), the journal-ownership handover and the schema rule (4.4/4.5), the front or the
drain (4.4), the announce + pull (4.3), the workers' pointer and the batch loop (4.9).

## 6. Premises in the brief that the measurements corrected

1. "version check 50-70 ms" - the CLI check end to end is 2.26 s here (process + Lua boot + ledger).
   The 50-70 ms is at best the version probe alone; the number a node pays is the 2.26 s.
2. "wa's binary is 79 MB" - the binary this node runs is 79,400,744 B, but every published release
   asset is ~54.7 MB (wa-x86_64 for node-2104a4d88a37: 54,689,480 B). Two different builds are being
   called the same thing; the difference is not explained here and should be, before a download
   budget is quoted (the 3.74 s measured is for the 54.7 MB asset).
3. "components 41 MB" - correct: ~/.wasm-agent/components is 41 MB; the Lua tree is 5.6 MB.
4. "an update request that died in the relay's 42 s budget" - confirmed in the records, and the
   mechanism is visible: the master's request is the thing that dies, not the peer's install
   (failed/1795517588 says the installer ended and nothing was installed, and the request was
   re-queued once).
5. The brief's "how many sessions each install paused in the last 3 days" cannot be answered from
   the store that holds it: ~/.wasm-agent/deploy-paused keeps only the current cycle. 8 sessions
   paused today is the answer for today, not for three days.

## 7. Open, named, not answered here

- Why work's build of 5bb28d8a produced no binary after 361 s (no error lines, no binary, sentinel
  built fine). Until it is answered, work installs only from a published file.
- Whether the 14-release window in the digest fallback is the right bound (measured: it did not cover
  a two-day-old rust tree). Proposal: search all node-* manifests (813 B each, 95 today) instead of
  the newest 14, and have the publisher record "covered by node-X" so the landing row carries it.
- The front: process count, memory, and who restarts it. Not measured; one more 140 MB process if it
  is a node, unknown if it is a small native listener.
- The worker boundary (4.9), which the brief says "must be answered in this report". It is not
  answered: a version directory gives a worker session no isolation whatsoever on the same home, so
  the boundary has to be a policy/tool wall (worker-write-guard) plus, if it must hold, a separate
  home. That is a decision for Fable, not something this round can measure without spending a
  worker's own turns.

## Texts to approve

None: this round changes no product string. When slice (a1) lands, the two strings it adds are the
landing row's release state and the prebuilt-only refusal, and both will be listed verbatim here.

## Evidence, so the next session does not re-measure

    avell installs:   ~/.wasm-agent/sentinel/deploy.out (145 "--- deploy unit" lines, 21 today;
                      83 lookups, 79 no-published; the phase table of section 1)
    landings:         ~/Work/missions/_quick/landings.jsonl (kind + seconds + load per landing)
    paused sessions:  ~/.wasm-agent/deploy-paused/*.json (8 today, one per session)
    install surface:  ~/.local/bin (wa 79,400,744 B; rollback/ 84 MB; 44 wa.prev* = 1.4 GB;
                      installed.txt; no versions/)
    work:             build-status.json {state:failed, phase:"compiling: no built binary ...",
                      started_at:1795534134, at:1795534495}, deploy.out tail, build-logs/
    E1/E2:            /tmp/upd-exp (script /tmp/upd-exp.sh printed the pointer switch in us, the
                      start-to-health ms, the RSS, and the run_journal_already_owned refusal)
    repo facts:       scripts/lib/node-binaries.sh:17-52, scripts/deploy.sh:1059,
                      scripts/landing-queue.mjs:87-135, lua/core/land.lua:3170-3185,
                      ~/Work/missions/land-quick.sh:14, lua/core/deploy_pause.lua:1-30,
                      lua/core/memory.lua:385-397, lua/core/update.lua:1-24

---

# Round 2 (24/11): a3, a4, the digest walk, --land, the pause log - measured

Where the work lives NOW (24/11, after the gate): this branch carries the REPORT only. The code that was
written while this report was being measured went to its own branches and landed there: the pause log as
990d2587, the paged and bounded digest walk (with the <limit> fix Fable asked for) as ba364987, the
download-path tamper rows as a6523e0f, and the install mode fix as 10c90583, all on main via
change/updates-never-touch-r2. wa update --land went to change/updates-never-touch-land (9e93056a, then
the install rework 3b7f61b5). The shas cited below are the ones that carry each change on main; this
branch no longer contains the code, which is why the citations were rewritten rather than left pointing
at commits a reader cannot find.

## a3 - a full scratch install from the published artifact, with the phase table

Fixture: /tmp/a3, its own HOME and WASM_AGENT_HOME, its own port (8899/8900), the real published
release node-5bb28d8a1f51 (x86_64 wa 55,294,776 B), no fleet, no build. The download half was driven
through the shipped library, not a re-implementation (. scripts/lib/node-binaries.sh;
wa_node_binary_download <repo> <commit> <triple> <cache>), which is what deploy.sh calls.

    fetch + verify + cache   8835 ms   (gh, 55.3 MB; signature first, then sha256 and size of both
                                        binaries, .complete written last)
    installed pair           2 files, wa + wa-sentinel, from the verified cache entry
    wa --version             wasm-agent v0.1.2 . v5bb28d8a
    start -> /health 200     936 ms    (RSS 130,448 kB)
    /health                  build=5bb28d8a, state=idle, capabilities=152

Against round 1's table for the same commit built here: preflight 1.5 + fetching 15.2 + compiling
227.3 + proving 0.9 + installing 20.8 = 265.9 s of phases. So the published file makes the pre-swap
cost 8.8 s instead of 243.4 s (27.7x on the part an artifact can remove); the swap (stop, install,
start) is the same in both cases.

WHAT IT DOES NOT PROVE, said plainly: the bytes are the binary PAIR. A complete install also needs
the Lua tree (212 files), the wasm components, the scripts and the job templates at that commit, and
those come from a checkout - deploy.sh installs them from the tree it deploys. So "no node needs a
checkout" is not true yet for the per-landing artifact: a3 proves the binary half end to end (fetch,
verify, install, run, health), and the gap between "binary pair" and "complete install" is the one
thing the brief's PART 1.1 asks for that the round-1 design did not name. Decide it before version
folders: either the artifact becomes a complete install (binary + lua tree + components + scripts in
one tarball with its own manifest rows), or every node keeps a checkout and the artifact only removes
the compiler.

## a4 - the four tamper refusals, on the real bytes and in the tree

On the verified /tmp/a3 cache, each case in a fresh stub served through the product's own
WA_NODE_BINARIES_URL mechanism (documented in node-binaries.sh for exactly this), fresh cache each time:

    case                        rc   refusal (named)                 cache entry written
    one changed byte             5   node_hash_mismatch              absent
    truncated by 4096 B          5   node_hash_mismatch              absent
    SHA256SUMS.sig removed       2   release_unsigned                absent
    SHA256SUMS removed           2   node_release_incomplete         absent
    manifest names another
      commit (second gate)       2   node_manifest_commit_mismatch   absent
    untouched control            0   -                               PRESENT (.complete)

Every refusal happens before anything is written: no .complete marker, so no later deploy can read a
refused release as verified. A truncation is caught by the hash, not the size, because the size check
follows the hash - worth knowing, not a defect.

In the tree (landed as a6523e0f): scripts/test-deploy-node-binaries.sh rows 11 (a) unsigned, (b) one changed byte, (c) a
manifest naming another commit. (a) is the case the tree did not have on this path; (b) and (c)
restate refusals it already made. The file is already wired into scripts/test.sh.

PRE-EXISTING RED, named: scripts/test-deploy-node-binaries.sh fails at 5bb28d8a in a separate
worktree with "the installed prebuilt supervisor is not executable" - the same row, before any change
in this branch. My rows run before it and pass.

## The digest walk (brief item 4)

Changed (landed as ba364987): wa_node_release_list pages the release API (100 tags a page, up to 50 pages,
WA_NODE_RELEASE_LIST_SECONDS default 25); the digest search asks for 200 tags instead of 20 and stops
at WA_NODE_RELEASE_DIGEST_SECONDS (default 20); the refusal says how many it scanned and whether the
bound stopped it.

Measured here on the real channel:

    tags listed                  96 in 3.3 s (one paged gh API walk)
    digest walk, unbounded       112.2 s for all 96 releases (about 1.1 s each: one network round
                                 trip per manifest)
    digest walk, default bound    20.0 s, 14 releases scanned, and the refusal says so:
                                 "stopped at the 20s bound"

So "search all manifests" and "stay inside a deploy's decision time" do not both hold at 1.1 s per
release. The fix that makes both true is one fetch, not a faster walk: publish a cumulative digest
index with each release (previous commits -> their compiled_inputs digest and target rows), so the
answer for the whole channel is one small asset read. Recommendation for Fable: do that inside slice
(a1)'s publisher, not a bigger bound.

## Item 5 - why 79 MB locally and 55 MB published

Measured, one line: the published artifact is stripped and the deploy's own build is not -
strip(wa 79,400,696 B) = 56,074,848 B against the published 55,294,776 B (and stripping the published
binary again changes 8 bytes), so the 24 MB is debug symbols: not zigbuild, not embedded assets.

## Item 6 - the pause log (landed as 990d2587)

<data>/deploy-paused/pauses.jsonl gets one JSON row per event: "paused" (session, at, source, to,
request, by) when the pause is decided, and "released" (session, wake, at) when the install ended and
release_due let the resume go. Best effort: a log that cannot be written never costs a pause or a
resume, and both writers are injectable so the test touches no real directory.
scripts/test-deploy-pause.lua gained 11 checks (105 -> 116) and fails on the base tree.

## wa update --land <sha|latest> [--build] (change/updates-never-touch-land: 9e93056a, reworked by 3b7f61b5)

Download-only, and it changes no default. Refusals by name, each with a next line: land_target_invalid,
land_needs_tree (both for `latest`), land_not_on_main, land_pinned, land_not_published (whose next names
--build as the explicit opt-in). Ready: land_ready, whose message says the deploy cannot compile.

Measured end to end on a scratch install against the real release:
    - 5bb28d8a1f51 -> "the published file ... is verified on this machine, so the deploy that installs
      it will not compile anything", cached under <install>/node-binaries/5bb28d8a1f51/
    - 8362c4e0 (a landing with no published file) -> land_not_published, carrying the library's own
      words (node_release_unavailable ... gh could not download ...) plus the --build next line
    - "nope" -> land_target_invalid, before any question about the network is asked
scripts/test-update-land.lua (15 checks) is wired into scripts/test.sh next to the treeless row and
fails on the base tree. One bug found and fixed in the same commit: the first runner asked the verdict
before it asked the download, so every target read as unpublished and nothing was fetched.

## Texts to approve (verbatim)

1. help: "  --land <sha|latest> [--build]   install ONE landed commit from its published file (download only;"
2. help: "                                 --build is the explicit opt-in to compile it here instead)"
3. land_target_invalid: "this is not a commit: --land takes a 40-hex commit, a 12-hex abbreviation of one, or `latest`."
4. its next: "ask for `wa update --land latest`, or name the commit from `git log origin/main`."
5. land_needs_tree: "`--land latest` asks for the newest landed commit, and this install has no tree to read main from."
6. its next: "name the commit instead (wa update --land <40-hex sha>), or install with scripts/install.sh first."
7. land_needs_tree (main unreadable): "this tree cannot read origin/main, so \"the newest landed commit\" is unknown here."
8. land_not_on_main: "that commit is not on main, so it is not a landed commit and no node installs it."
9. its next: "land it first - a landing is what makes a commit installable - then ask again."
10. land_pinned: "this node carries an active pin, and --land does not move a node that was put somewhere on purpose."
11. its next: "clear the pin (wa update --unpin), or say --force --reason <text> and the reason is recorded."
12. land_not_published: "nothing is published for this commit on this machine's target, so installing it here would compile it."
13. its next: "run `wa update --land <sha> --build` to compile it here (your explicit choice), or publish it (bash scripts/publish-node-binaries.sh --ensure --publish)."
14. land_ready: "the published file for <sha12> is verified on this machine, so the deploy that installs it will not compile anything."
15. its next: "install it: `wa update` (this node's own deploy), or the sentinel will do it when this node is idle."
16. digest refusal (changed): "node_release_unavailable: none of the newest <N> published releases scanned was built
    from the compiled inputs of <sha12> (compiled_inputs=<digest>) for <triple> (paged list, <the whole list |
    stopped at the Ns bound>; WA_NODE_RELEASE_SEARCH=<n>, WA_NODE_RELEASE_DIGEST_SECONDS=<n>)"
17. pause log rows: {"at":<epoch>,"event":"paused","session":"<id>","since":<epoch>,"to":"<sha12>",
    "source":"install|request","request":"<id>","by":"<user>"} and
    {"at":<epoch>,"event":"released","session":"<id>","wake":"<id>"}

## Still open, not mine

- a1 (the publisher at the landing door): the orchestrator's.
- a2 and (b)(i): update-reports-what-happened's follow-by-itself slice.
- After the cut, MEASURE only: E3 (two owners in the run journal, each owning its own rows - owner_boot /
  owner_process_id exist on operations; is it a change of the ownership check or of the schema?) and the
  listening socket held outside the node (systemd socket unit / fd handoff).
- The two decisions this round could not close: the artifact must become a COMPLETE install (a3's gap),
  and the cumulative digest index (item 4) instead of a bigger bound.

## Step 0 (24/11, URGENT): is "the installed prebuilt supervisor is not executable" real?

FIXTURE, with a latent gap named. Evidence, in order.
1. The row (scripts/test-deploy-node-binaries.sh, the `-x` assertion after the extracted
   sentinel-install step) creates its destination with `printf ... > $si_install/wa-sentinel`, i.e.
   mode 0644, and the product's step installs with `cp -f` over the existing file
   (scripts/deploy.sh:1790, :1814-1815). Measured on this machine: `cp -f` over an existing 0644
   destination leaves it 0644, a fresh copy from a 0755 source gives 0755, and a fresh copy from a
   0644 source gives 0644 - so the assertion is testing the fixture's own mode, not the product's.
2. The source handed to that step in production is executable: the download path chmods both
   binaries after the signature and every pin (scripts/lib/node-binaries.sh, "VERIFY FIRST, THEN
   +x"), and the cache of the real release measured here is `-rwxr-xr-x` for wa and wa-sentinel
   (node-5bb28d8a1f51, 55,294,776 B and 6,177,600 B).
3. The node Victor is about to update already carries the bit: on work, `stat -c %a` answers
   755:/home/agent/.local/bin/wa and 755:/home/agent/.local/bin/wa-sentinel, so the overwrite keeps
   0755 and the supervisor installed is executable.
4. WHY IT IS RED AT BASE: the same row fails at 5bb28d8a in a separate worktree, so it is not this
   branch - it is a test that builds its own 0644 destination and then asserts the product keeps the
   bit it never had. Nothing on work's path can fail this way today.
THE LATENT GAP, worth one line in a later slice: the product does not ENSURE the bit, it inherits
it - a node whose wa-sentinel was ever 0644 (or a fresh install from a 0644 source) would install a
supervisor that cannot run, and no step would say so. A `chmod +x` after the install would turn
this row into a real guarantee instead of a fixture coincidence; it is a deploy.sh (install path)
diff, so it waits for Fable rather than riding along here.
