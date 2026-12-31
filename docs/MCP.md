# MCP extensions and Jobs

MCP connects app capabilities; Jobs owns automation. We adopt Pi's extension
pattern (explicit discovery/registration/lifecycle), not its packages, runtime or
auth. Reference: MCP 2025-11-25; negotiated versions also include 2025-06-18 and
2024-11-05. This is tools interoperability, not a claim of greater task speed.

## Concurrent writes (local registry connectors)

By default a write owns the connector for its run. Only when the server supports
concurrent requests and the effects are independent, a local operator can replace
its policy in chat, for example `/mcp sample lanes create_note=1 edit_note=1 post_event=2`.
Use exact server tool names, not the namespaced aliases. Confirm at the terminal.
`/mcp sample lanes off` restores exclusive writes. This is not a read grant.

* Lanes 1–8 group **writes**, not sessions or accounts. Different runs may own
  distinct lanes at once. Same-lane conflicts still return `resource_busy`;
  unlisted writes conflict with every lane. Reads retain their existing policy.
* Policies are local to the registry row and probed schema. A replacement policy
  cannot overlap another run's previous generation. Replacing the definition
  drops the policy. Never configure lanes across mixed host versions sharing a
  resource store: upgrade all writers first, and drain claims before downgrade.
* A lane is a durable run claim, not a shared transport. Timeouts do not retry
  writes. Resolve uncertain claims through the usual evidenced reconciliation.
  App-specific facades and other nodes are outside this local scheduler.

## Transport and authority

`scripts/mcp-client-core.mjs` supports newline JSON-RPC stdio and Streamable HTTP
JSON/SSE replies: initialize → initialized → paginated tools/list → optional
single tools/call. HTTP uses negotiated session/version headers, HTTPS or explicit
loopback HTTP, refuses redirects and ends sessions (405 means DELETE unsupported).
No legacy HTTP+SSE, OAuth login, sampling, elicitation, prompts, autonomous tasks,
background event subscription or automatic tool replay. See
[the progressive envelope contract](PROGRESSIVE-ENVELOPE.md).

The native Lua manager uses existing supervised `host.operation` program/argv
execution. Approved reads reuse caller/session/credential-bound connections,
with an idle close and native operation deadline; initialization/list are not
repeated for each call. Catalogue-change notifications invalidate cached discovery;
silent unannounced changes require explicit re-probe. Generic writes, probes and
WhatsApp stay request-scoped with full-tree settlement. Persistent read replies
prove an exact retained call, not that their live session has settled. Unknown
submission/confirmation stays held durably and is never retried. Ordinary model
replies omit repeated catalogues while keeping exact protocol/effect evidence.

Bounds: 1 MiB request file; 32 MiB protocol exchange; 24 MiB stdio line; 32 tool
pages / 1,000 discovered tools; 128 KiB selected schema/description budget before
enabling; 80 MiB retained reply envelope. Crossing a bound fails visibly, never
silently truncates or advances a job cursor. Results retain exact JSON object,
array and null shapes via `result_json`; schemas use validated explicit raw JSON.
Images/resources remain raw evidence with unsupported-delivery labels, not visual
inspection or automatic URI loading. Retention is explicit, not a total disk quota.

Server code is **operator-trusted executable code, not an OS sandbox**. Probe runs
its startup/handshake but calls no app tool; protocol success does not prove a live
account/page. Server annotations/instructions grant no authority. Approved tool
descriptions are untrusted catalogue data. Credentials in env/header configuration
are variable references; never put secrets in command arguments or URLs. Header
credentials, recognizable credential env names and explicit `secret_env` tags
are redacted before results are stored/exposed. Metadata containing those values
refuses before a tool call. Nonstandard credential env keys must be tagged.

**Residual of the `read` grant, stated:** an agent's unrestricted shell running as the same user can fake a terminal (`script(1)`,
unsetting `WASM_AGENT_PROVENANCE`) or write the registry in `memory.db` directly; the terminal check and the
typed line stop the plain paths, and the real boundary is the shell's sandbox.

## Delegating calls to a child

`spawn` and `subagent` start take `locks.mcp`, an array of exact callable MCP names
or exact local connector IDs. Omit it (or pass `[]`) for **no MCP calls**. A connector
ID selects only the enabled, approved, callable tools the caller holds at admission.
The grant is the sorted, deduplicated list in `receipt.locks.mcp` and the child's
allowed tools, not a subscription to that ID. A child with `may_spawn` must delegate
again explicitly; an ID cannot recover a withheld or newly added tool. An unknown
or empty selection by ID, a wildcard, a peer-only name, or an unheld tool refuses
the start. Neither a preset nor `locks.tools` grants MCP; `mcp` management is never
delegated.

A bound worker may use its explicit grant, including non-read calls, only with an
allocated, available workspace. The validated worktree supplies the call's cwd;
it does not sandbox an operator-trusted connector or change its configured cwd.
Registry, vault and effect checks still apply at invocation. Worktree allocation
for a local orchestration worker is independent of permission to land. Omitted
path, node and budget restrictions stay in force when spawning a grandchild.
See `scripts/test-spawn-mcp.lua`.

## Registry and Engine

`lua/core/mcp.lua` stores `mcp.extensions.v1` in SQLite meta. Updates use a single
native atomic expected-value CAS, not a Lua-spanning transaction on a shared DB.
`GET /mcp` reads inventory only. Master-only `POST /mcp` accepts list/put/probe/
enable/disable/remove; changes require `expected_revision` from the current inventory.
Removal refuses an enabled connector (disable it first) and leaves a revision bump, so a
stale editor cannot recreate or clobber another entry.
New/edited definitions and every successful or failed probe stay disabled until
explicit enabling. Failed probes are durable. Changed tool input schemas refuse
before dispatch and invalidate approval. No live PID/continuous health is invented.

A **call never reverses the operator's decision**. A refusal that says the
connector's catalogue changed (`mcp_tool_schemas_changed`, `mcp_catalogue_changing`)
is answered before dispatch - nothing is issued against a schema nobody approved - but
it no longer sets `enabled=false` or discards the cached probe: it records
`probe_stale` in the registry, the connector stays on with its approved tools in the
catalogue, and `/mcp` reports `stale - re-probe` instead of `disabled`. A passing
call, a probe and an enable each clear the note. Before 10/11 a call did disable the
connector and drop its probe, which is how a connector the operator had enabled came
back disabled after a deploy, with its tools gone from the catalogue
(`scripts/test-mcp-registry-state.lua`).

A read session reserves uncertainty in `meta` *before* submitting, so a read that may
have been issued is never replayed. The reservation is released by an answer: a
verified result, a refusal the server itself returned (`mcp_rpc_error:`), or a
submission that was never issued. A marker left behind by a process that died is
reconciled from the evidence on disk - the request written before submission and the
retained answer beside it - and only when that evidence is definite in the same sense;
a complete result whose sha256 the lost reply would have confirmed keeps the marker,
and a new call is issued only after the old reservation is released
(`lua/core/mcp_session.lua`, `scripts/test-mcp-session-settlement.lua`, and
`scripts/test-mcp-recovery.lua` for the no-replay line).

Definitions have id/name, transport, program/args or url, optional absolute cwd,
`env`/`headers` reference maps, optional `secret_env` target-env-key array, `vault_headers`
(http only: one header -> the wa-vault entry that holds its token; see "Who owns a remote connector's token"),
`timeout_seconds`, and `tools` mapping exact names to locally approved read/write.
Namespaced tools are `mcp_<id>_<sanitized-name>_<hash8>`. Guests gain nothing;
children need exact approved names within the caller ceiling and an explicitly
operator-authorized profile. Generic writes and probes refuse required coding
workspaces because their filesystem scope cannot be proved. Existing narrow app
facades retain their own scope/effect rules.

Engine's MCP topic precedes Jobs. Reads coalesce per node/account, don't wait for
main/child inference, retain data and editor drafts on errors, and offer explicit
Refresh. Controls are single flight, revision fenced and never automatically
replayed. Stale/foreign reads cannot repaint a new scope or overwrite a mutation.
An uncertain control requires inspection and a new explicit decision.

## Federation: every master uses every peer's connectors

A connector belongs to the machine that holds it (a linked WhatsApp device, a mail credential file, a
loopback service), so a copied definition cannot run elsewhere. `lua/core/federation.lua` leaves each
connector where it is: a master lists each peer's enabled connector tools as
`peer_<peer>__<tool>` and a call runs ON that peer through the signed node call, under
that peer's own guards - its write gates, approvals and refusals still decide. Nothing secret moves and no
node is configured by hand.

The name is the ONE spelling every surface uses and the sandbox can bind (30/11): both halves map every
character outside `[%w_]` to `_`, exactly as the guest's own identifier rule does, so a connector whose tool
names carry a hyphen (`mcp_colmeio-cloud_search` on work) becomes `peer_work__mcp_colmeio_cloud_search` -
the name the model's connector index prints, the name `tools.<name>` binds inside a script, and the name
`select:` resolves. `federation.placement(name)` is the one owner of where a name lives and whether it can be
called now; the index, `/mcp`, `wa mcp list` and the call itself all read it, from the cache and never from
the network.

TWO TOOLS UNDER ONE NAME ARE REFUSED BY NAME. The mapping is not one-to-one: a peer's
`mcp_colmeio-cloud_search` and `mcp_colmeio_cloud_search` both become `peer_work__mcp_colmeio_cloud_search`.
Both are still listed - one is never silently shadowed by the other - each catalogue entry says which name it
collides with, the connector index says the name stands for more than one tool, and a call, a `select:` or a
`describeTool` by that name answers `federation_name_collision` with both candidates and runs nothing
(`federation.claimants` / `federation.collision_text`). The spelling from before the rule changed (it kept
`-`: `peer_work__mcp_colmeio-cloud_search`) still RESOLVES - `federation.old_name` - so a saved spell or an old
transcript works, and the answer carries `renamed_to` with the name to use from now on, once.

A PEER THAT STOPS ANSWERING KEEPS ITS LAST CATALOGUE, marked offline with when it was last seen. Its names
therefore stay listed (the refresh no longer deletes a node's tools when the node goes down), `wa mcp list`
says `work (offline since 3 h ago): colmeio-cloud 2 tools`, and a call to one of its tools answers at once
with ONE short true sentence - `work is offline since 3 h ago: peer_work__mcp_colmeio_cloud_search did not
run, nothing was sent.` - with the tool named by the callable name, never by the peer's own spelling (work's
own tool is `mcp_colmeio-cloud_search`, which no surface prints or binds, so teaching it would send the
reader after a name that does not exist; the answer's own `tool` field carries the same callable name). The
sentence adds `The same connector is on <node>: <callable name>.` only when another peer that answers right
now really holds that tool (`M.elsewhere`). No probe and no relay hold: the answer comes from
`M.peer_state`, and nothing is dispatched. A mark older than `federation.RETRY` is rechecked once by
`federation.recheck`, which asks two cheap facts and never the peer's catalogue - the roster this node
holds, then the `/lookup` precheck that says whether the peer is attached - so a node that comes back is
callable in the same turn (the call uses the tool name it already has), and a peer that is black-holed costs
neither the relay's 20 s attach hold nor a catalogue question. The recheck is bounded by
`federation.RECHECK_S` (1 s).

A KEPT CATALOGUE EXPIRES: a node that leaves the roster (unbound or removed) drops out at the next refresh
that could read a roster naming at least one peer (a read naming nobody removed nothing - that is a read
that did not happen), and one still bound but last seen longer ago than `federation.M.KEEP` (7 days) keeps its
entry and folds to one row, `work (offline 9 days): 2 tools, not listed`, with its names gone from the model's
connector index. That expiry is the ONE case where availability changes the prompt prefix, once per peer per
week - never on a flap: a peer going offline or online changes no byte of the connector index (measured: 1022
bytes either way with one fixture peer, `scripts/test-peer-tools-where.lua`).

The catalog refreshes when a node is bound (the binding tick that reaches `accepted`), when a peer is
promoted to master, and when it is older than ten minutes; listing tools reads the cache and never waits on
the network. A peer on an older build (no `federation` capability) is kept in the catalog with its reason and
no tools. Guests neither list nor call. Proof: `scripts/test-federation.lua`,
`scripts/test-peer-tools-where.lua`.

## Credentials by vault reference, and sharing a connector

A stdio definition may name node-vault entries instead of a key file: `"vault_env": {"COLMEIO_TOKEN":
"colmeio_cloud"}`. At launch the kernel opens the node's vault and puts each value in the client's
environment (`rust/wa-capabilities/src/operations.rs`); the client hands it to the server under that name.
The registry, the request file and every transcript hold the NAME only. Only the kernel's own MCP launch
(`lua/core/mcp.lua`, `lua/core/mcp_session.lua`) may send `vault_env`: the `operation` tool and the HTTP
operation route strip it, so a model cannot point a program of its own at an entry. A node whose vault does
not open (`wa vault status`) refuses the launch with `vault_unavailable` rather than starting without the key.

### Who owns a remote connector's token: the wa-vault service (C2, 13/12)

An http connector whose header needs a token names a **wa-vault entry** for that header, never a variable:
`"vault_headers": {"Authorization": "colmeio-cloud-token"}` (one header; an https upstream, loopback http for
tests; the header is never also in `headers`). The service that owns the value is wa-vault (`vault/wa_vault.py`,
its own process and storage, no read path). The flow (`lua/core/mcp_token.lua`, `lua/core/mcp.lua`):

- **The one ask.** `/mcp <id> login`, in an interactive master chat (or a master's own top-level session),
  opens one secret page whose first line
  is the destination host and who asked, then the header and its prefix (`Authorization: Bearer ****`). The user
  types the bare token; it goes straight to the vault's `/login/mcp/<entry>`, which binds it to the definition's
  url. A `--once`, worker, peer or wake turn asks nothing: it answers `needs_token` and that step. `add ... token`
  (the model's door) writes the connector off and answers the same. keys.lua is not this store any more.
- **Which token.** The registry row records the entry's generation and `set_at` from the vault's answer to that
  store. Every request names the generation (`X-Wa-Vault-Generation`), so a token placed by anything else is
  refused by the vault before anything is sent, and the row says `token changed outside wa (<set_at>); replace it:
  /mcp <id> login`.
- **At call time.** The client sends to `<vault>/mcp/<entry>` with the placeholder `wa-vault-brokered`, and the
  vault sets the real header toward the bound upstream only. The value is never in this node's processes, request
  files, registry, transcripts, environment or argv. The vault is used over loopback, https or an address of this
  host only; anything else refuses before the page opens.
- **The words**, all from `mcp.reason`: vault down, vault refused, needs token, token changed outside wa, vault too
  old (a vault with no `/mcp` route), token refused (the upstream answered 401/403), client too old.

**Why an environment reference goes stale.** A header or env entry that names a variable (`"headers":
{"Authorization": "X"}`) reads it from the process that launches the client, and every `wa` process reads
`~/.wasm-agent/env` once, when it starts. So a value added or replaced there reaches a restarted `wa serve`, never
an open chat; the reason names which process lacks it. A chat's operations supervisor builds every child's
environment from its own (`rust/wa-capabilities/src/operations.rs`). Since 13/12 a process never adopts the
supervisor its previous image started (`owner_exec` in the rendezvous), a superseded supervisor exits once its
operations settle, and `/restart` drops the variables the old image read from the env file so the new image reads
it again. A token belongs in wa-vault, where one store reaches every process at its next call.

`/mcp <key> share <node> [replace]` copies a connector to a peer (`lua/core/federation.lua`, `import`): its
definition, plus the script files a custom one runs (built-in scripts ship with every install and are never
replaced). The peer writes them into its own script directory, moves every path from the sender's home to
its own, and registers the definition **disabled**. No credential travels: the answer names the vault
entries to store there (`wa vault set <entry> --stdin`), then `/mcp <key> probe` and `/mcp <key> on`.
`/mcp`'s first page is two groups of rows (`lua/core/mcp_list.lua`, 24/11): **wasm-agent built-in MCPs**
(a connector that runs a shipped script - Gmail's `mcp-mail.mjs` - and the built-in WhatsApp service) and
**User MCPs** (added on this node). A row is a mark, a short name (32 characters at most) and `"<n> tools"`,
or - when the connector is not healthy - the state in at most two words (`needs token`, `server changed`,
`not reachable`, `disabled`) in place of the count. A name is a name: a description never appears in a row,
and nothing in a row is cut at 80 columns. The same connector on another node is not a row of its own: one
folded row PER NODE, named after the node with its state and what it holds - `work (offline since 3 h ago):
colmeio-cloud 2 tools` - opens to rows named `<connector> on <node>`. It used to be a single row counting
what it hid (`On other nodes - <n> hidden`), which named no node and did not list a node that was down; a
retired registry entry is still folded under `<n> retired`, because its tools are no longer offered to the
model. A folded page says which kind it is (`page.fold`), so a renderer or a test never has to recognise it
by its words. Enter on a row opens exactly what it opened before: the connector, its state, its error in full, its
tools and their input fields, and the actions (`Reconnect`, `Turn on`/`Turn off`, `Sign in`).
`wa mcp list` prints the same groups and the same columns as plain text, with no turn and no model
(`lua/core/mcp_cli.lua`, `run_cli`); `wa mcp list --all` also prints what the list folds away, since a pipe
cannot open a row. Built-in or added-here is decided once, by `mcp_command.origin_of`, and carried on the row
as `origin`.

Neither surface asks another node to draw itself (25/11). The rows for the connectors that live on other
nodes come from the federation cache, and the list says how old that answer is and which verb re-reads it:
`other nodes: read 3 min ago · /mcp refresh re-reads them` in a chat, `· wa mcp list --refresh re-reads them`
in a pipe. The WhatsApp row's chat count is the one other number that needs a node, so it is read only when
the count is already cached (the row then says `chats unknown`); `--refresh` and `/mcp refresh` are the one
path of each surface that waits, and they say what came back. A pipe has no keys, so `wa mcp list` does not
print the panel's key hint row (`Enter opens a connector · Esc or ← closes`) - the chat panel does.

### What an approval covers, and what the kernel re-checks

An operator's `/mcp <key> probe` (or `on`) is the approval, and it is a digest rather than a boolean since
18/11 (form `mcp-vault-approval/v3` since 20/11): the row records a SHA-256 over the launch - the program,
the directory it runs in, the plain (non-vault) environment it asks for, its arguments in order, **every
file the launch can run or load**, and the vault environment names it asks for (`M.vault_manifest` in
`lua/core/mcp.lua`). "Every file" means, and means only:

* this node's MCP runtime in the script directory: the files that actually speak MCP for a connector;
* the connector's own program, when it is not the platform's. A platform program is one under
  `/usr/bin`, `/bin`, `/usr/lib`, `/nix/store`, `/snap`, `/System`... that is ROOT-OWNED and not
  group/other-writable, with every directory above it the same; on Windows the prefix list alone is the
  rule. `/usr/local/bin` and `/opt/homebrew` belong to the USER on macOS, so a homebrew interpreter is a
  file this digest hashes;
* **the interpreter the launch actually spawns** - `WA_NODE`, then the copy the installer provisions, then
  `node` on `PATH`, resolved through the PROCESS `PATH` a spawned child inherits
  (`host.executable_on_path`, the function the kernel starts a bare program name with) and through its
  realpath - unless that file is the platform's own. That process is the one the vault values are put in, so it is a file the digest names or
  there is no approval. `<data>/node` is also a `secret_guard` root, so an agent tool cannot replace it;
* every argument, resolved the way node resolves it: from the connector's own directory when the definition
  names one, and in node's own order - the exact name, `.js`, `.json`, `.node`, then the directory
  (`package.json`'s `main`, then the index files). So `program /usr/bin/node, args ["server"], cwd
  /home/u/conn` covers `/home/u/conn/server.js`, and `.mjs`/`.cjs` are not implied. The value of an
  option (`--mode stdio`) is a value, not a file;
* what those files run in turn: a JS `import` / `require` / `new Worker('literal')` of a local path, a
  shell `source` / `. ` of a path, and a wrapper that RUNS another script (`exec ./inner.sh`,
  `bash ./inner.sh`).

What cannot be covered is REFUSED by name (`mcp_vault_code_not_covered`, whose `problems` list says why),
never hashed and left open: an argument that may name a file and cannot be resolved (a file that is not
there at approval time can be there at launch), a name MORE than one file answers to (which one runs would
be node's priority, not the approval's), inline code (`node -e`, `sh -c`, `eval`, `new Function`,
`require('vm')`/`import('node:vm')` in any quote including a template literal,
`process.getBuiltinModule('vm')` in either its call or its destructuring form,
`runInThisContext`), a shell command substitution, an `exec` of a value, a connector's own
`child_process` / `Worker` / `process.dlopen`, a package runner (`npx`, `uvx`...), an import of a
bare package or by a computed name, and a PROGRAM that is an interpreter this digest cannot follow
(`python*`, `perl`, `ruby`, `php`, `lua`, `deno`, `bun`, `java`...; `docs/VAULT.md` has the list). The node's own MCP runtime is
exempt from the `child_process` rule and from nothing else: it IS the harness that spawns the connector,
its bytes are in the digest, and the request seal below is what checks the program it spawns.
`docs/VAULT.md` has the full list.

Three checks use the digest, and either of the first two refuses:

* the console gate recomputes it before a call, a probe or an enable - `mcp_vault_approval_stale` when a
  script, an argument, the cwd or the environment changed after the operator approved it,
  `mcp_vault_approval_missing` for a row approved before this form, `mcp_vault_code_not_covered` for a
  connector whose code cannot be closed;
* `rust/wa-capabilities/src/operations.rs` recomputes it from the bytes on disk immediately before it reads
  a value - `vault_approval_required`, `vault_approval_digest_form`,
  `vault_approval_unreadable:<path>`, `vault_approval_script_not_covered:<path>`,
  `vault_approval_program_not_covered:<path>`, `vault_approval_program_not_absolute:<path>`,
  `vault_approval_package_runner:<path>`, `vault_approval_path_not_absolute:<path>`,
  `vault_approval_argument_unresolved:<value>`, `vault_approval_argument_not_covered:<path>`,
  `vault_approval_argument_ambiguous:<value>`, `vault_approval_file_not_found:<value>`,
  `vault_approval_inline_code:<flag>`, `vault_approval_program_not_allowed:<program>`,
  `vault_approval_program_not_native:<program>`, `vault_approval_program_wrapper:<program>`,
  `vault_approval_program_missing:<program>`,
  `vault_approval_program_native_not_executable:<program>`, `vault_approval_argument_not_allowed:<value>`,
  `vault_approval_native_unreadable:<path>`, `vault_approval_native_changed:<path>`,
  `vault_approval_native_not_covered:<path>`,
  `vault_approval_interpreter_not_covered:<path>` or `vault_approval_mismatch`. Nothing is
  launched and no value is read. The same files are hashed AGAIN once the launch has started
  (`vault_approval_changed_since_check:<path>`): an operation whose bytes changed in between is killed
  and its result is never returned - and the refusal says the value had already been put in the child's
  environment at launch, so it is to be treated as exposed and rotated;
* the request file the child reads is checked against the same approval and sealed (next section).

Editing a connector's script, an argument, its cwd, the environment it asks for or the interpreter the
node spawns after the approval therefore voids it, and so does a deploy that replaces the MCP runtime or an
upgrade of the interpreter: a vault connector asks for the operator's probe/on again.

**What the digest does not promise.** It is a statement about FILES at two moments - before the spawn and
again just after it - not a sandbox. The hash and the child's `open(2)` are not one atomic step, so a
rewrite that lands between them is caught only if it happens before the second hash, and the operation is
then killed with whatever it already did; the window is milliseconds and it is not zero. A platform-owned
interpreter is trusted by ownership (root-owned, not group/other-writable), never hashed, so a package
manager that replaces it is outside the digest. On Windows there is no uid to read, so the prefix list
alone decides what is the platform's. A binary's bytes are hashed and not parsed: what a compiled program
does at run time is not priced here. And the agent and the node still run as one uid, so an approval ROW
can still be forged by hand (the residual hole `docs/VAULT.md` states).

### The request the child reads, and why it is sealed

A request-scoped call is a file: `lua/core/mcp.lua` writes the whole launch to
`<data>/mcp/requests/<uuid>.json`, and `scripts/mcp-client.mjs` spawns `server.program`,
`server.args` and `server.cwd` FROM that file, with the vault values in its environment. A read session
has the same shape (`<uuid>.seed.json`, `scripts/mcp-session.mjs`). The approval covers the CONNECTOR's
command, so the kernel checks that the file names exactly it:

* `seal_request` (kernel) refuses `vault_request_program_mismatch`, `vault_request_arguments_mismatch`,
  `vault_request_cwd_mismatch`, `vault_request_environment_mismatch`,
  `vault_request_file_not_covered:<path>`, `vault_request_program_not_covered:<path>`,
  `vault_request_path_not_absolute`,
  `vault_request_transport_not_checked`, `vault_request_unreadable` or `vault_request_unnamed`, and hands
  the child the sha256 of the exact bytes it read (`WA_MCP_REQUEST_FILE`, `WA_MCP_REQUEST_SHA256`);
* the child hashes the bytes IT read, once, and refuses `mcp_request_not_approved`,
  `mcp_request_path_mismatch` or `mcp_request_changed_since_approval` before anything is spawned or
  connected - so a rewrite between the kernel's check and the child's read is refused rather than run.

`<data>/mcp/requests` is in `lua/core/secret_guard.lua`'s roots as well, with a note that says what it
is instead of the credentials sentence, so the plain routes to it are refused to the agent's own tools.

**What this does not fix.** The agent runs as the node's uid, so the row itself is still reachable by a
route the tool-level guard does not see (a deliberately obfuscated shell write; the plain routes are
refused, `lua/core/secret_guard.lua`) and an approval can be FORGED with a matching digest. The complete fix
is an operator-SIGNED approval, verified against a key that does not live in the store under check (the
separate-uid vault) - a follow-up, named in [VAULT.md](VAULT.md), not claimed here.

## WhatsApp first

2026-10-17: [operator-directed management](WHATSAPP-OPERATOR-MANAGEMENT.md) was a
separate provisioned CLI/API capability, NOT generic MCP `send_message` or a
permission widening of this read boundary. GENERAL responder sends remain refused.
14/11: that route is RETIRED. WhatsApp has ONE send surface, `mcp_whatsapp_send`,
and the `/approve` gate decides whether a message waits as a draft ([APPROVE.md](APPROVE.md)).
The old name answers one sentence and nothing runs behind it.

A peer that still exports a WhatsApp spelling (`whatsapp_operator`, or an older build's
`whatsapp_read`) contributes no row to `/mcp` and no tool to this node: the name is a
spelling of the one surface (`lua/core/whatsapp.lua`), so the fleet view cannot show a
send path that this node has no way to call.

The Node MCP bridge (`scripts/mcp-whatsapp.mjs`, `scripts/whatsapp-mcp-client.mjs`) was deleted
on 10/11/2026: WhatsApp reads answer from the native index (`whatsapp_native`) and the
`wa-whatsapp` component, so no Node server is registered for WhatsApp on any node. The connector
HTTP client the bridge also carried survives as `scripts/whatsapp-connector-http.mjs`, imported by
the operator send path and the readiness check. A binding still uses ONLY explicit linked-device account,
generation, exact chat scope, connector URL and credential FILE references.
Explicit operator-wide bindings can read a service account approved with --all-chats;
child/event reads stay narrow and model arguments cannot grant account scope. One
server-side scoped query produces a globally capped page and stable before cursor,
including source freshness/sticky gaps. Per-item posting diagnosis is read-only.
Read_snapshot/lookup_self/inspect_chat access the durable journal without read
marking or chat opening. Remote access requires authenticated trusted-CA HTTPS;
numeric loopback HTTP is allowed locally. Redirects, insecure TLS and credential
URLs refuse. Protocol probing does not prove app identity or authorize effects.

### One surface, since 11/11 (#118)

WhatsApp has exactly one model-facing surface on every node, nine tools with exact
names and no namespace hash or peer prefix:

`mcp_whatsapp_contacts`, `mcp_whatsapp_search`, `mcp_whatsapp_read`,
`mcp_whatsapp_reactions`, `mcp_whatsapp_media`, `mcp_whatsapp_download`,
`mcp_whatsapp_backfill`, `mcp_whatsapp_send`. The eight are what the model is offered;
`mcp_whatsapp_send_status` survives only as a hidden compatibility alias of
`mcp_whatsapp_send({id, wait_s:0})` - callable, in no catalogue and no guidance.

`lua/core/whatsapp.lua` owns them: the schema the model reads and the call that runs live
in one file, so they cannot drift apart. They are called from code mode like every other
connector (`await tools.mcp_whatsapp_read({chat: "Laura"})`).

**List conventions.** Use `limit` and `cursor` for pages, `view` for the default row shape and
`fields` to select individual public keys. The native WhatsApp `read`, `search` and `contacts`
implement these together. Only send options advertised by a connector's schema; external MCP servers
own their own contracts.

```js
// One chat: omit captions, replies, reactions and unrelated messages.
const filters = {chat: "Laura", direction: "outgoing", has: ["media"],
  kinds: ["image", "video", "document"], since: "2026-12-01",
  fields: ["id", "at", "kind", "filename", "size"], limit: 100};
const page = await tools.mcp_whatsapp_read(filters);
// All chats: count sent attachments by kind instead of collecting pages.
const summary = await tools.mcp_whatsapp_search({from: "me", has: ["media"], group_by: "kind"});
```

- Filters combine before pagination. `kinds` is an OR list instead of `kind`. `has:["media"]`
  requires indexed attachment metadata, not a link or a promise of downloadability. `from` accepts
  a sender JID, a person's name or `me` (the account's outgoing flag). `direction` can be `incoming`,
  `outgoing` or `any`. `since` and `until` are inclusive epoch seconds/ms or UTC midnight `YYYY-MM-DD`.
- `view:"compact"` omits bodies. `fields` replaces the row selection; optional keys can be absent.
  `view:"full"` opts into bounded full text; omitting `view` preserves the original snippet response.
  `view:"count"` returns `matched` with no rows. `group_by:"kind"` implies a count and adds e.g.
  `groups:{image:42,video:12,document:7}`. Omit `fields` and cursors when counting.
- `matched` is the total before paging, `returned` the rows delivered, including after byte limits.
  When `has_more`, repeat with the same filters and `cursor:page.next_cursor`. `before`/`next_before`
  are still accepted for reads. Cursors assume the same ordering, not a frozen snapshot. Contacts
  count matching chats; two addresses for one person may fold into a single candidate.

The account lives on exactly one node, so a call on a node that runs no `wa-whatsapp`
component does not queue a job nothing can settle (#99). It is **routed to the node that
holds the account**, reads and effects alike (operator decision, 11/11: a master uses every
tool from any node):

| tools | on a node without the component |
| --- | --- |
| all eight, reads and effects | asked of the node that holds the account, under the same name, and the answer says `served_by` / `asked_owner`. The effect happens where the worker is and under the owner's own guards (`whatsapp.send`: rate limit, daily cap, audit) - a refusal the owner makes travels back unchanged. `send` is queued on the owner's durable queue with `wait_s:0` and the wait after it is a loop of short state reads of that job, never one long call; `download` answers a file path ON the owner node, which `served_by` names |

What is still refused - `whatsapp_component_absent`, with the next step in the note - is what
routing cannot answer: no node known to hold the account, or an ambiguous fleet (two holders
are never resolved by picking the first).

**What was retired, and why.** The same questions used to exist under three spellings:
`whatsapp_*` (the local tools), `peer_<node>__whatsapp_*` (the same four tools federated) and
`mcp_whatsapp_native_*_<hash8>` / its peer-prefixed form (the same questions again, through an
MCP connector and its namespace hash). A session asked to "send a nice message to Laura" spent
six calls guessing those spellings and then guessed a phone number (session 570a0da0, 11/11).
Since then:

* `federation.exported()` exports no WhatsApp tool: the account node answers the surface's own
  capability instead (`lua/core/server.lua`, all nine verbs);
* `mcp.schemas()` publishes no tool of a connector in the WhatsApp family (`whatsapp`,
  `whatsapp_*`); such a connector stays in the registry, is still probed and toggled, and `/mcp`
  reports it as `superseded_by_mcp_whatsapp`;
* a call to a retired name answers `whatsapp_tool_renamed` with the `use:` field naming the tool
  to call, so a session that remembers the old spelling recovers in one step;
* `scripts/test-whatsapp-one.lua` fails if any of those spellings reappears in the catalogue the
  model is offered, the tools this node exports, or the rows `/mcp` shows.

The nine read/refusal tool names of the **MCP component** (`rust/components/mcp-whatsapp`,
which answers the old Go connector's loopback API) are still read_snapshot, read_newest,
list_chats, posting_status, read_field, lookup_self, inspect_chat, download_audio and
send_message - but that component is the dead bridge the cutover retires
(`docs/WHATSAPP-MCP-QUEUE.md`), and its tools are no longer offered to the model. Page-v2
responses have an incremental4MiB JSON budget and explicit ordered oversized
references, not silent text clipping. Exact field reads are16KiB base64 chunks with
optimistic versions; cursors are live scoped keyset windows, not pinned snapshots
or cryptographic scope tokens. See [byte contract](WHATSAPP-BYTE-PAGES.md).
Download_audio and
send_message explicitly refuse: media belongs to the private deterministic worker,
and GENERAL model sends cannot prove cross-device draft safety. No invented draft
absence, raw/backend fallback or generic owned-MCP send registration.

The bounded optional `list_chats.refresh_names:true` enrichment (unfiltered max32
observed rows/max3 group queries), SDK PN/LID label provenance and safe aggregate
hold/name coverage are specified in [WHATSAPP-COVERAGE.md](WHATSAPP-COVERAGE.md).
No new registered tool or profile grant is implied. The verified operator route may
execute this same CLI/MCP on server through an already authorized native peer;
credentials remain server-local. A local generic registry or exposed HTTPS port is
not required by that route. Versioned refresh reports refuse old unsupported servers.

The read adapter also supports observed-name/identifier `list_chats.query`,
`read_snapshot.conversation_id` narrowing, body/transcript `query` and inclusive
source-time `sent_since`/`until`. Exact ID disambiguation, partial coverage and
same-filter cursor continuation are required. Names are observed protocol labels,
not real-world identity verification. Private `--profile-file` stdio registration,
local CLI examples and coordinator-only live acceptance are in
[WHATSAPP-OPERABILITY.md](WHATSAPP-OPERABILITY.md).

Deterministic original-chat transcripts for BOTH incoming and own synchronized
outgoing audio use the separate explicitly activated connector policy, not model
send authority. Product recognition default is EN; configure this operator PT per
account. No initial-history posting, hosted fallback or fake translation. Jobs
does not run this connector/STT or enable a responder.

See [the service component](SERVICE-COMPONENTS.md) and
[WHATSAPP-MCP-QUEUE.md](WHATSAPP-MCP-QUEUE.md) for what the MCP can reach today. Production
pairing and real posting are separate unperformed operator proofs.


## Web research

`web_search`/`web_read` are fixed read-only MCP-backed native facades, discovered
through the stable envelope. The live default is anonymous DuckDuckGo HTML;
public HTTPS static source reading/cache refs are supported, not Firecrawl rendering,
PDF or browser actions. Queries leave the machine; no account/paid key is configured.
Private targets/credentials/challenges refuse. See [PROGRESSIVE-ENVELOPE.md](PROGRESSIVE-ENVELOPE.md)
for exact cache, permission, paging and shadow-benchmark limits.

## Focused proof

- `node --test --test-reporter=tap scripts/test-mcp.mjs scripts/test-mcp-session.mjs scripts/test-web.mjs`
  uses private stdio/HTTP peers, credentials, malformed output, schema change and
  timeout/no replay. The operator route retired on 14/11 is covered where it now lives:
  `scripts/test-whatsapp-one-surface.lua` (no peer export, no catalogue row, and the one sentence a
  retired name answers), and the Go connector's own process test went with that connector in Phase 4
  (11/11). No real WhatsApp messages
  or paid model.
- `node scripts/test-mcp-native.cjs <built-wa> <fresh-evidence>` and `--post`
  verify private native SQL/operation source plus standalone embedded paths.
- `node scripts/test-mcp-ui.cjs <fresh-evidence>` and `--post` verify real Chromium
  inventory, controls, retained drafts/errors and scope/child isolation. A private
  guard-removal mutation must fail. Also run `scripts/test-ui.ps1`.
- WhatsApp connector, batch-tool, profile and
  instruction checks remain focused regressions. Verify embedded module freshness
  and actual installed script closure separately. Self-review, ordinary canonical
  main merge and remote readback; gate_verified:false / release_verified:false.

Read-only live identity proof is separate from fixtures and never authorizes a
third-party send. Routine code proof is not installation proof; Sentinel installs
one exact merged source generation while idle and records its actual verification.
