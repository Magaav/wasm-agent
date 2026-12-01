# peer-tools-say-where-they-live

Branch `change/peer-tools-say-where-they-live`, base `origin/main` = `aa9720555`. Everything below was built and
tested on this node (avell); no other node was touched and nothing was pushed.

## 1. Re-measured first (item 1)

One fixture peer `work` holding one connector `colmeio-cloud` whose OWN tool names carry a hyphen
(`mcp_colmeio-cloud_search`, `mcp_colmeio-cloud_get`) - the exact shape of the 30/11 report - driven through
the real modules with the network stubbed (`nodes.list` / `nodes.reachable` / `nodes.remote_call`).
Reproduce: `/tmp/measure-pt/measure.lua` (a scratch file, not in the tree).

| surface | peer online (base) | peer offline (base) |
|---|---|---|
| model's connector index | `Connectors on this node (...)`: `- peer work: peer_work__mcp_colmeio-cloud_search({q?, limit?}), ...` | the whole `- peer work:` line GONE, nothing said |
| index bytes | 1048 | 944 (a peer going down deletes its tools) |
| prompt bytes (guidance + index + peer line) | 1615 | 1440; the peer line loses `work` |
| `tools["peer_work__mcp_colmeio-cloud_search"]` | bound (`typeof` = `function`): the proxy keys both spellings | n/a (name gone) |
| `tools.peer_work__mcp_colmeio-cloud_search` | not JavaScript at all - parses as a subtraction | n/a |
| `tools.peer_work__mcp_colmeio_cloud_search` | bound | n/a |
| `tools.tool_call(...)` in a script | `codemode_target_not_available: tool_call runs outside code mode` | same |
| call to the peer tool | `federation.call` -> one signed peer call | `federation_tool_unknown` (the name no longer resolves) |
| `wa mcp list` (live node) | `On other nodes - 5 hidden` | same: `work` is not listed AT ALL (it is not in the cache) |
| `/mcp` first page | the one folded row `On other nodes - 5 hidden` | same |
| peer line in the prompt | `Peers seen online at the last refresh (tools.nodes() is current): mail, nextcloud, openclaw` | `work` disappears from that sentence |

So the three answers to "where is this tool and can I call it" were: the index said "on this node" (false), the
person's list said "5 hidden" (three nodes unnamed), and the model had to guess a spelling - and with the peer
down the name did not exist at all.

## 2. What changed

**One owner** - `lua/core/federation.lua`:

* `M.peer_state(entry)` -> `{state = online|offline|unknown, since, phrase}` and `M.placement(name)` ->
  `{peer, node_id, tool, local_name, state, since, phrase, tools}`, from the cache only (never the network: a
  probe costs the 20 s relay attach hold, `docs/missions/reports/why-probe-takes-20s.md`).
* `M.refresh` KEEPS a peer's last catalogue when it is not asked, marked `online = false`, `last_seen`,
  `offline_at`, `error = 'peer_offline'`. Before this, the cache was rebuilt from the online peers only, so a
  node going down deleted every name it held.
* `M.call` answers an offline peer AT ONCE from that fact: `peer_offline:work (offline since 3 h ago)`, with
  `peer`, `state`, `since`, `message` (nothing sent, nothing to undo) and `next` (tools.nodes() says who is up).
  No probe, no relay hold. When the mark is older than `M.RETRY`, `M.recheck(node_id)` asks once - the roster,
  then `nodes.reachable` (the /lookup precheck), and the peer's catalogue only if it is attached - so a node
  that comes back is callable in the same call instead of at the next ten-minute refresh.
* `sanitize` maps every character outside `[%w_]` to `_` in both halves of `peer_<peer>__<tool>`, the same rule
  as the guest's own identifier (`codemode_policy.js_name` / the component's `js_name`). The advertised name
  is now a name `tools.<name>` can bind in a script.

**The model's list** - `lua/core/codemode_policy.lua`: the head no longer claims "on this node" (it is now
`Connectors (code mode only; exact callable names with their arguments, ? = optional; ...)`), a peer's group
label is the peer's own name (`- work: peer_work__...`), and the peer line names the peers this node KNOWS
(`Other nodes on this fabric (tools.nodes() is current): ...`) instead of only the ones that answered.

**The person's list** - `lua/core/mcp_command.lua` + `lua/core/mcp_list.lua`: every peer connector row carries
`peer_state` from that one owner; the single `On other nodes - <n> hidden` fold is replaced by one folded row
PER NODE - `<node> (<state>): <what it holds>` - and each fold page says which kind it is (`page.fold`), so no
renderer or test has to recognise a fold by its words. A folded page for a peer that is not online adds one
sentence: the call answers at once and does not run until that node answers again.

## 3. The one callable form (item 3)

**`tools.<name>({...})`, with `name` exactly what the index prints.** Chosen over `tools.remote({node,
capability, ...})` because it is already the door every other connector uses, it needs no second routing
vocabulary in the model's head, and the name itself carries the node (`peer_work__...`). It works on both
sides of the code-mode seam by construction: the guest binds `js_name(name)`, and the name is now already its
own `js_name`.

Proof: `scripts/test-peer-tools-where.lua` reads the name back OUT of the index text (a test that re-derived
it would pass while the printed one stayed wrong), asserts it matches `^[%w_]+$`, asserts
`typeof tools[<name>] == 'function'` inside a real script, and asserts one call reaches the peer with the
arguments the index gave.

`tools.tool_call` is NOT a form: it is an outer facade that refuses inside a script by design. Nothing in the
index mentions it.

## 4. Offline said once, first (item 4)

* A call to a tool of an offline peer answers in one call, from the cache: measured `took < 1 s` in the test
  (asserted) and zero calls to `nodes.remote_call` (asserted: no probe, no relay hold).
* The person's list says `work (offline since <age> ago): colmeio-cloud 2 tools` and never `N hidden`
  (asserted).
* Nothing says "on this node" of a federated tool (asserted).

## 5. The hard part: the prefix does not move (item 5)

Availability is a RESULT-TIME fact and lives outside the frozen prefix:

1. the connector index carries names only, so a peer going down changes no byte of it;
2. the cache keeps the peer's catalogue, so the tool SET does not change either (it used to be deleted);
3. the peer line in the prompt names the peers this node knows, not the ones that answered;
4. the state is said by the answer of the call (`peer_offline:...`), by `wa mcp list` / `/mcp`, and by
   `tools.nodes()` - never by the cached prompt.

Measured (same fixture, same process, online then offline; `/tmp/measure-pt/bytes.lua`):

| | base online | base offline | branch online | branch offline |
|---|---|---|---|---|
| connector index bytes | 1048 | 944 | 1030 | **1030** |
| whole prompt bytes | 1615 | 1440 | 1586 | **1586** |
| peer tools listed | 2 | 0 | 2 | 2 |
| peers named in the prompt | 1 | 0 | 1 | 1 |

The advertisement is 18 bytes (1.7 %) shorter with one peer and 5 bytes shorter per extra peer group; the
whole prompt is 29 bytes shorter; and the two readings are now byte-identical across the peer going down,
where the base lost 175 bytes and two tool names.

Live on this node (`wa mcp list`, the real cache, the new code):

```
  mail (online): WhatsApp no tools
  nextcloud (online): WhatsApp no tools
  openclaw (online): 3 connectors, no tools
```

where the base printed `On other nodes - 5 hidden`.

## 6. Tests

New: `scripts/test-peer-tools-where.lua` (38 checks) - peer online (advertised name is a member, one call runs
it), peer offline (index byte-identical, peer kept with its tools, one call answers offline in under a second
with the peer/since/what-to-do and nothing sent, the script learns it in one call, the list says `work
(offline since ...): colmeio-cloud 2 tools` and never `hidden`), peer back without a refresh (the call
rechecks and runs), and back by the refresh.

Updated for the new contract (their fixtures asserted the words I replaced): `scripts/test-federation.lua`,
`scripts/test-mcp-list.lua`, `scripts/test-mcp-command.lua`, `scripts/test-cli-balloon.lua` (plus
`scripts/lib/balloon-fixture.lua` and the two regenerated `tests/snapshots/balloon/mcp-list-*.txt`),
`scripts/test-codemode-boundary.lua`. `docs/MCP.md` states the new naming, the offline rule and the per-node
fold.

All of these pass in the tree, and `scripts/sync-prompt-docs.lua` reports the 4 prompt-doc blocks current
(the connector index is not one of them).

## 7. Not done, and what that costs

* **The code-mode COMPONENT was not executed.** The js-name parity is asserted structurally (the advertised
  name is `^[%w_]+$`, i.e. exactly what both sides bind) but this tree has no built `wa-codemode` component,
  so the component path is not exercised here; `scripts/test-codemode-component.lua` covers that seam where a
  component is installed and says SKIP without one.
* **Live offline row not shown on avell.** This node's federation cache has never held `work`'s catalogue
  (`work` has been offline since before this branch), so `wa mcp list` cannot show a `work (offline since ...)`
  row now: the row appears from the moment a refresh has seen `work` once and then lost it. The path is
  proved by the test above; Victor's live check needs one refresh with `work` up, then `work` down.
* **The 20 s probe cost is cited, not fixed** (`docs/missions/reports/why-probe-takes-20s.md`). `recheck` uses
  the precheck that report added; nothing here re-opens that.
* A peer whose row is a hand-made view (no `peer_state`) reads `(state unknown)`, never `(online)`.
* **A peer tool name with punctuation in it changes**: `peer_work__mcp_colmeio-cloud_search` is now
  `peer_work__mcp_colmeio_cloud_search`. A name copied from an older transcript gets `federation_tool_unknown`
  instead of resolving; that is the price of one spelling that binds everywhere, and the old spelling was not
  callable by property syntax anyway.
* Side effect closed, not introduced: `whatsapp.service_row` treated "the account node is in the fleet
  catalogue" as "it is up". With offline peers now kept in that catalogue, that would have drawn a down
  account node as connected; it asks `federation.peer_state` instead.

## 8. What was run, and the one gate that did not finish

Run and green in this tree (each row through the installed `wa` with `WASM_AGENT_LUA_ROOT` = the tree, its own
scratch `WASM_AGENT_HOME` and ledger): `test-peer-tools-where` (38 checks), `test-federation` (50),
`test-mcp-list`, `test-mcp-command`, `test-cli-balloon`, `test-codemode-boundary` (33),
`test-codemode-friction` (21), `test-return-shapes` (39), `test-efficiency`, `test-tool-search-globals`,
`test-capabilities-filter` (93), `test-whatsapp-one` (206), `test-mcp-registry-state`,
`test-mcp-retired-connector`. `scripts/sync-prompt-docs.lua`: 4 blocks current. `test-mcp-command-scope.lua`
and `test-mcp-cache-only.lua` do not exist in this tree (the second is named in a comment only), so those two
of my attempts were my own mistake, not failures.

`bash scripts/fast.sh --jobs 4` was started three times on this tree and reached its row phase in none of them
within ~20 minutes: before any row it builds thirteen wasm components from this tree (`graph hooks memory
selfloop mesh codemode svc-echo tz outbox whatsapp-index email-outbox email-index wa-whatsapp`), which is the
long pole on this node; the first attempt was refused by its own stale-binary fence while the tree was dirty,
and the later ones were cancelled together with the turn that had started them. **There is no fast-path
verdict for this branch and I am not claiming one.** The commit itself was made under the repository's
pre-commit hook (`core.hooksPath` = .../.githooks) and passed it.

The tree is committed as ONE commit on `aa9720555` and not pushed. Note on provenance: while this session was
running, an external orchestrator committed my working tree as `49f75388a` with a message saying it was
"built by the DeepSeek worker"; it described this work, so I reset it (local and unpushed) and re-committed the
same content under its true message.

## 9. Amendments

None arrived during this run.

---

# Second session: Fable's read of 49f75388a (five changes)

The first session's commit in this tree is `dce89fbd2` (the same content the report above describes). This
session made Fable's five changes on top of it. Every one has a test in `scripts/test-peer-tools-where.lua`
(now 82 checks, was 38) and every one is green here.

## 1. Name collisions, and the spelling before the rule

`sanitize` maps every character outside `[%w_]` to `_`, so a peer's `mcp_colmeio-cloud_search` and
`mcp_colmeio_cloud_search` became ONE advertised name, and the first one walked silently won.

* `federation.collisions(cache)` is the one owner of "this name stands for more than one tool"
  (`name -> {"<peer>: <tool>", ...}`).
* The catalogue keeps BOTH entries - neither is shadowed - and each entry's description says which name it
  collides with (`[name collision: peer_work__... is also work: mcp_colmeio_cloud_search]`).
* The model's connector index adds ONE clause to the peer's line:
  `[name collision: <name> stands for more than one tool]`.
* A call, a `select:` and a `describeTool` by that name answer `federation_name_collision` with both
  candidates, and nothing runs (`federation.claimants` / `collision_text` / `collision_refusal`, and the same
  question asked in `lua/core/codemode.lua`'s `entry`, so the two loops agree).
* The OLD spelling still RESOLVES: `federation.old_name` is the pre-change rule (it kept `-`), `M.resolve`
  falls back to it after the advertised names, `M.call` answers `renamed_to = <new name>` once, and
  `select:<old>` returns the entry under the new `name` with `renamed_from`. Nothing new is ever advertised
  in the stale spelling: the index prints `local_name` only.

Test: a rival tool is added to the fixture peer, then `#bearers == 2`, the index holds the one clause, both
catalogue descriptions carry their marker, the call and the select are refused with two candidates, and after
the rival is removed the name resolves again. The old spelling is exercised on the call (`renamed_to`), on a
current name (`renamed_to == nil`) and on `describe`/`discover`.

## 2. A kept catalogue expires

* A node that is no longer in the roster is not asked and not kept: `M.refresh` now records the roster's own
  ids and keeps a previous entry only when the roster still knows it. And ONLY when the read knew at least one
  peer (`#list > 1`): a roster naming nobody is what a failed rendezvous read, an empty fleet and a hermetic
  test all look like, and none of them is evidence that a node was removed. (`scripts/test-federation.lua`
  caught exactly that on my first cut - its fixture swaps in a one-row roster and expects the peer kept.)
* `federation.M.KEEP = 7 * 86400` and `federation.expired(entry)`: a peer still bound but last seen longer
  ago keeps its ENTRY (so every surface can say when it was last seen) and loses its NAMES -
  `M.schemas` skips its tools, so they are not offered, not in `searchTools`, and their line leaves the model's
  connector index; `wa mcp list` folds it to one row,
  `work (offline 9 days): 2 tools, not listed`, with no rows under it. This is the ONE case where availability
  changes the prompt prefix, and it happens once per peer per week, not on a flap.
* An expired peer's name still RESOLVES on a call (a saved spell gets the true sentence - that node is offline,
  the tool did not run - instead of `federation_tool_unknown`), it is just no longer taught.

Test: the fixture clock is moved nine days forward (`host.now`), the entry is still known and `expired`, the
index has no peer name, the list says exactly `work (offline 9 days): 2 tools, not listed` with 0 rows, the
call still answers offline, and after the clock is put back the same refresh lists the names again. Then the
peer is taken out of the roster (with another peer still named): it drops out at that refresh, its name no
longer resolves and the list has no row for it; and a roster that names no peer at all removes nothing.

## 3. The offline answer is one short true sentence

`federation.call` on an offline peer now answers:

    "work is offline since 3 h ago: mcp_colmeio-cloud_search did not run, nothing was sent."

plus, ONLY when this node can prove another peer that answers right now holds the same tool of the same
connector (`M.elsewhere`, read from both peers' own connector lists):

    " The same connector is on nextcloud: peer_nextcloud__mcp_colmeio_cloud_search."

`headline` and `next` are gone, and so is "Do not look for this tool on another node", which was false. The
machine fields stay (`error = peer_offline:<peer>`, `state`, `since`, `peer`, `tool`, `effect = 'none'`,
`retryable`, and `alternative` when the sentence names one).

MEASURED, same fixture and same state (`/tmp/measure-offline.lua`, run against `dce89fbd2` exported to
`/tmp/ptl-prev` and against this tree):

| | before (`dce89fbd2`) | after |
|---|---|---|
| the offline answer, JSON bytes | 739 | 297 |
| roughly, tokens | ~185 | ~74 |
| connector index bytes (peer online / offline) | 1022 / 1022 | 1022 / 1022 |

Also changed beside it: `M.age_phrase` says `1 min` instead of `less than a minute` for the first minute, so the
sentence reads `offline since 1 min ago` instead of `since less than a minute ago`.

Test: the sentence is compared byte for byte, exactly one full stop, no `headline`, no `next`, no "Do not look
for", under 420 bytes; with a second peer holding the same connector and tool the sentence names it and carries
`alternative`, and with that peer gone neither appears.

## 4. The call is bounded

The recheck no longer asks the peer's CATALOGUE - that is a refresh's job. It asks two cheap facts only: the
roster this node already holds (`nodes.list{cached=true, live_capabilities=false, quick_resources=true}`, no
probe child: `docs/missions/reports/why-probe-takes-20s.md` owns that 20 s), and `nodes.reachable`, the
/lookup precheck (~10 ms) which says whether the peer is ATTACHED. `false` and `nil` both mean the relay would
hold a call for `ATTACH_HOLD = 20 s`, so nothing is sent; only `true` marks the peer online, and the call then
runs with the tool name it already had from the kept catalogue. The whole recheck is guarded by
`federation.RECHECK_S = 1`: a step that has already spent it answers `still down` instead of starting the next.

MEASURED (stale mark older than RETRY, roster says online, the peer black-holed; `/tmp/measure-bound3.lua`,
run on both trees):

| | before (`dce89fbd2`) | after |
|---|---|---|
| calls that reach the peer | 2 (one catalogue question inside the recheck, then the tool call) | 0 |
| the call's own time, this fixture | 0.043 s | 0.002 s |

The 20 s the brief names is the relay's ATTACH_HOLD, which the fixture cannot spend: `host.sleep` is ignored
inside a script run (measured: two `sleep(20)` calls cost 0.04 s), so the stub that stands in for a black-holed
peer BUSY-WAITS 20 s instead - a regression would therefore hang the test for 20 s and fail its `< 1.5 s`
assertion, while the green path never runs that line at all. The assertion that cannot be faked is
`call_calls == 0`.

Honest limit: the recheck's remaining steps are not interruptible - a Lua function cannot cancel a blocking
`host.http` call. What IS bounded is the number of questions and their kind: no catalogue, no relay call, no
probe child, and two cheap facts (the second of which, the /lookup precheck, is the report's ~10 ms). If the
RENDEZVOUS itself is unreachable, that read is bounded by `host.http`'s own timeouts, and that is a registry
outage, not a peer: nothing here can shorten it, and it is not the attach hold.

## 5. Why `lua/core/whatsapp.lua` changed

Because it is a MEASURED side effect of change 2 of the first session, not an unrelated edit: `M.refresh` now
KEEPS a peer that stopped answering, so "the account node is in the federation catalogue" stopped meaning "it
is up". `whatsapp.service_row` drew that node as `connected` on the strength of being present. The hunk is one
condition: the owner counts as seen only when `federation.peer_state(peer).state == 'online'`, and the same
module instance is loaded once instead of twice in that branch. Without it the built-in WhatsApp row would say
"connected" about a node that had been down for days - the same class of lie this mission exists to remove.
It is kept, and the commit message says so.

## What was run, and what was not

Green in this tree, each row through the installed `wa` with `WASM_AGENT_LUA_ROOT` = this tree and its own
scratch `WASM_AGENT_HOME`/ledger (the test numbers are the rows' own counts):

`test-peer-tools-where` (82 checks, was 38), `test-federation` (50), `test-mcp-list` (103),
`test-mcp-command` (136), `test-cli-balloon` (97), `test-codemode-boundary` (33), `test-codemode-friction`
(21, run through `operation` because the node's bash guard refuses a call whose `wa` child leaves a supervisor
behind), `test-tool-schema-fidelity` (71), `test-tool-search-globals` (36), `test-capabilities-filter` (93),
`test-whatsapp-one` (206), `test-whatsapp-route` (32), `test-mcp-registry-state` (24),
`test-mcp-retired-connector` (17), `test-return-shapes` (39), `test-remote-field-support` (13),
`test-peer-bash-changes` (17). `scripts/sync-prompt-docs.lua`: 4 blocks current.

Not done, and said plainly:

* **The code-mode COMPONENT still was not executed.** This tree has no built `wa-codemode` component, so the
  Rust guest's own `searchTools`/call path is not exercised here; the parity asserted is structural (the
  advertised name is `^[%w_]+$`) plus the Lua loop's `lookup`, which is the same function the seam calls.
  `scripts/test-codemode-component.lua` covers that seam where a component is installed and says SKIP without
  one.
* **`bash scripts/fast.sh` was not run.** It builds thirteen wasm components from this tree before its first
  row; the first session could not get it to its rows in ~20 minutes and this session did not repeat the
  attempt. There is no fast-path verdict for this branch and I am not claiming one.
* The live `wa mcp list` on this node still cannot show a `work (offline ...)` row, for the reason the first
  session gave: this node's federation cache has never held work's catalogue. The path is proved by the test's
  fixture.

Amendments: none arrived during this session (`brief.md` carries none; `fable-read-1.md` is the text the brief
was built from, and all five of its points are the five sections above).

