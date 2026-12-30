# Provider management and wa-vault

## Deterministic recovery: `/provider`

In `wa chat`, open `/login` for sign-in or `/provider` to switch the current chat.
OpenCode Go, the Claude subscription and Anthropic API keys use their existing
credential routes.

### OpenAI subscription on Linux

Choose **OpenAI (ChatGPT subscription)** in `/login` and start device sign-in.
Enter the code only on the displayed OpenAI page. Finish in the browser and
choose **Check sign-in and use for this chat**. A pending login can be opened
again in the same session or cancelled. Use `/provider` to switch, `/model` to
choose a model and `/reasoning` to select an effort.

WA uses the native Responses connector and the node's private file
`openai-sub/credentials.json` under its data directory. This is a local
credential accessible to the OS user, separate from wa-vault. A previous
Codex CLI sign-in is not imported. Sign in once through the native flow.
Requests use the WA session ID for cache routing and replay encrypted
reasoning on the same model. Cache hits depend on the upstream service.

Open `/status` between turns for ChatGPT usage windows and reset times.
During a turn the panel uses the last reading. A failed lookup does not
establish that a subscription is exhausted.

Opening management changes neither account nor provider and never replays a failed turn.
Selection uses the existing persisted settings revision; subsequent turns see the change.
The window refuses selection/auth actions while its run is active. Runs pin their credential
source/generation; if a credential is replaced between rounds, a stale-generation request
fails before upstream dispatch rather than silently sending context to a new account.
An already-dispatched request may finish with its original credential.

Configured/enabled/source/error/unknown are distinct. Presence is **not entitlement proof**.
`GoUsageLimitError` with `limitName=monthly` is account/workspace monthly quota, not evidence
of an invalid token or a transient failure. A new key from the same exhausted workspace may
still fail. This feature does not reset quota, clear serving blocks, compact context, switch
models/providers, probe inference or retry quota automatically. The operator generates/enters
new keys, not an inference agent. Existing provider-serving recovery remains explicit; see
[PROVIDER-SERVING.md](PROVIDER-SERVING.md).

## Credential sources (independent per provider)

| Variable | Meaning |
| --- | --- |
| `WASM_AGENT_OPENCODE_GO_VAULT_URL` | Broker origin for Go, or `native` to use its legacy environment route |
| `WASM_AGENT_VAULT_URL` | Default broker origin when no per-provider override is present |
| `WASM_AGENT_VAULT_OPERATOR_URL` | Nonsecret browser operator-page origin; never a token-bearing URL |
| `WASM_AGENT_OPENCODE_GO_OPERATOR_URL` | Optional Go operator-page origin |

Source configuration is service/operator-owned and becomes effective through the normal
idle-safe service update, not an in-turn environment edit. Errors never authorize fallback.

Vaulted requests use `wa-vault-brokered`, not a key. Fixed routes:

- `/opencode-go/v1` -> `https://opencode.ai/zen/go/v1`
- `/anthropic/v1` -> `https://api.anthropic.com/v1` (a Claude Pro/Max subscription, OAuth)

The Anthropic route holds OAuth tokens, not a key: `/login` -> "Anthropic (Claude subscription)" asks the vault
for a sign-in link (`POST /login/anthropic/start`, PKCE made and kept in the vault), the person signs in in any
browser and pastes the `code#state` Anthropic shows (`POST /login/anthropic/finish`); the vault exchanges it
and keeps the tokens in `keys/anthropic-<account>.json` (0600). It refreshes an expired access token before
use, marks an account refused when a refresh or the API refuses it (shown on its `/login` row), and keeps
several accounts; `POST /login/anthropic/use` switches the active one without a new login. The flow and
every constant are pi's (vault/wa_vault.py cites file and line). Covered by `scripts/test-anthropic-subscription.py`.

Caller credential/Host/cookie/forwarding headers are dropped, redirects are not followed.
No endpoint returns credentials.

The **release signing key** (`release-signing`, ed25519) lives here too, and it has no proxy route at all -
every route for it is on the admin listener, so the agents' listener answers 404:

| Route (admin only, `X-Vault-Token`) | What it does |
| --- | --- |
| `GET /api/release-signing` | the key id and the **public** key; never the seed |
| `POST /api/release-signing/key` | generate the key inside the vault (`{"replace":true}` rotates it) |
| `POST /api/release-signing/sign` | `{"sha256": "<hex>"}` or `{"bytes": "<base64>"}` -> signature + key id |
| `POST /api/release-signing/backup` | the ONE offline backup: `{"path": "/abs/file"}` writes it 0600 without overwriting, `{}` shows it once; after either, every call is refused |

One log line per signature (key id and the manifest's sha256, never key material). Why the key is here and
how a node trusts it: `docs/INSTALL.md`, "Signed releases".

## Operator enrollment and secret entry

The node and parent app **never receive the vault admin token or a replacement key**.
The GUI now embeds a vault-owned, cross-origin password/enrollment box **inside the
OpenCode Go section of `/provider`**, replacing its former external-link-only workflow
at the human's explicit request. CLI management still prints the separate operator-page
URL instead of using its history-bearing terminal editor. No missing-service fallback
accepts a key in parent DOM, chat, configuration or native environment.

Only `GET /embed/go` is frameable, and only by the exact configured
`WA_VAULT_EMBED_PARENT_ORIGIN` (HTTPS, or explicit operator loopback HTTP). The full admin
page retains `frame-ancestors 'none'` and `X-Frame-Options: DENY`. The dedicated document
uses a restrictive self-only CSP, `form-action 'none'`, and a script/same-origin/forms
sandbox without navigation/popups. `allow-forms` is needed for browser submit/Enter events;
handlers prevent default and CSP denies every navigational form submission. Writes use only
fixed same-origin fetch endpoints. No wildcard CORS or parent-origin API credential relay exists.
The actual iframe source must be a different HTTPS/loopback origin at `/embed/go`.
Its bootstrap verifies the expected vault identity and exact parent against `/embed/config`
before accepting any input. Public identity/scope/channel values in the frame fragment
are **not credentials**; no key or admin token ever belongs in a URL or fragment.

Enroll privately with the labelled password token input, then paste the operator-generated
Go key in the labelled password key input and click **Save to vault**. Both secrets stay
in the vault frame's transient memory, never parent events, drafts/undo, WebStorage, logs,
model/tool arguments, clipboard helpers or credential-readback APIs. Cancel/close/scope
change clears fields; success clears the entered key. Enrollment is memory-only and must
be repeated after closing/reloading the frame. SOP prevents parent JS access, not a
compromised operator browser/debugger, hostile extensions, parent phishing or unrestricted
same-user OS access; the durable storage isolation prerequisite remains essential.

The parent grants each save intent only after current node/account/master/busy checks and
a fresh matching broker/source/identity/generation read. It validates the actual
postMessage source window, exact origin and per-frame channel plus a stable public
node/account scope (hash of public node ID and account ID, **not an auth token**).
A frame's `committed` message alone is never proof: parent rereads the actual route's
opaque current operation and generation and must match both. No message contains a key,
admin token, provider error body or credential-derived hash. A late old-scope reply cannot
act on a newly selected account/node. Opening/saving never selects a provider or probes inference.

The vault has separate listeners:

- proxy (`:8810`): fixed upstreams, presence/generation `/status`, write-only `/login/opencode-go`;
- admin (`:8801`): page plus token-authorized write-only API. At least 24 token characters are
  required at startup. No admin token belongs in the node/model environment or configuration.

Browser API requests must have the exact `WA_VAULT_ADMIN_ORIGIN`; the default is
`http://127.0.0.1:<admin-port>`. Configure the exact HTTPS origin behind a production reverse
proxy. Foreign/stale origins refuse even with a token; no CORS/redirect workaround is supplied.
Nonbrowser operator clients still need `X-Vault-Token`. The primary management link carries
only a public opaque vault identity (never a credential). Before showing enrollment fields,
the operator page checks its public `/identity` against that expected vault. Operator API
requests bind the observed instance as well as origin/generation. Migration verifies that
proxy and operator origins identify the same durable vault before sending authorization or
a key. A stale/wrong instance refuses rather than becoming a different account/source.
The ordinary node door (`POST /login/opencode-go`) can place or replace the Go key and can
never read one; removing a key stays on the operator page.

**The proxy listener answers only its own Host and never a browser, and a `/login` door only JSON.**
Every request on the proxy, on every route, must carry one `Host` equal to `127.0.0.1`, `localhost` or `[::1]` with the
proxy port; any other is refused `403 vault_door_host` before its body is read. A deployment that reaches
the proxy by another name (a container's DNS name, a published port, a LAN address) lists each exact
`host:port` in `WA_VAULT_PROXY_HOSTS` (comma-separated). A request carrying `Origin` or `Sec-Fetch-Site`,
on every route, is refused `403 vault_door_browser` before its body is read or a credential is used. Then,
before any `/login/*` door reads its body (`opencode-go`, `anthropic-api`, `anthropic/start|finish|use`,
`mcp/<name>`), `ProxyHandler.door_check` requires `Content-Type: application/json` (else
`415 vault_door_json_only`). The proxy's clients (wa's `host.http`, node's fetch for `/mcp/`) send JSON
and neither browser header.

The embedded form additionally uses `/api/embed/go/{prepare,save,state,cancel}` on the
vault admin origin. All require operator authorization, exact vault identity and a typed
public scope. Prepare durably fences a UUID operation **without the proposed key**; Save
atomically commits the credential plus operation/generation under the store lock once.
The durable nonsecret ledger survives reload/restart, so no browser storage is needed.
Transport can redeliver a request: the backend refuses a second save for that operation.
A conflict response alone does not prove the original outcome; exact operation readback
is required. There is no JavaScript credential retry loop or automatic new save intent.
Unknown sends hold Save disabled. Read status reconciles the exact historical operation;
explicit Cancel fences late sends only if not already committed, otherwise reports commit.
Closing does not cancel/retry a write. Superseded/stale operations are not success-looking.
At 1024 retained operations, preparation refuses for operator review instead of deleting
unknown evidence. The proxy exposes only the opaque *current* Go operation/generation for
parent readback, not ledger history or credentials. This is not a credential readback API.

Go Save carries an opaque operation ID and the observed credential generation. The store checks
and mutation share one lock. A stale/concurrent save refuses; success is reconciled using the
**exact operation and generation**, not presence. A lost response disables another Save until
status reconciles that operation. An unresolved/superseded result is not success and is never
automatically replayed. Removal is generation-checked and leaves an opaque tombstone.

Node management is master-only and local-target-only. Open a remote node's own UI directly;
there is no secret relay to whatever node the picker happens to select. Node/account changes
invalidate the panel's action scope. Guest/child inference has no admin enrollment authority.

## Masking and direct file import

`wa vault import-string NAME --from PATH` creates the same `string/NAME` as `/vault`.
Use the command directly on an authorized local file instead of asking a model to read
or paste it. It preserves final newlines, refuses duplicates and non-regular files,
and accepts nonempty UTF-8 without NUL up to 1 MiB. It does not delete the source.
The receipt `vault:NAME [...masked]` is not a generic permission to inject credentials.

In a top-level TUI use `/mask add NAME` and enter the Rust regex privately, or
`/mask add NAME PATTERN` to create the rule with no prompt (a top-level session or a queued line may
create one). `/mask list` shows names; `/mask remove NAME` still asks the human to retype the rule
name to confirm. At most 32 custom rules,
512 bytes per expression. Empty, invalid, and marker-matching patterns are refused.
Use patterns, not literal secrets. Built-ins cover recognizable token shapes and PEM/OpenSSH
private-key blocks. The native host applies the sealed string and rule set to text before
model dispatch, as well as to submitted chat and tool results. `[...masked]` indicates
hidden content, not a handle; an authorized reference must be supplied separately.

The native matcher also scans regular `*.key` files in `WASM_AGENT_KEYS_DIR` (default
`<home>/.wasm-agent/keys`) and plain-name text secrets imported into the vault. It refreshes
at each batch, so rotation takes effect without restarting the UI. A legacy file is limited to
1 MiB, the directory to 8 MiB of key data. An unreadable, invalid or linked key masks the
whole batch rather than skipping a possible credential. Lua hosts without this native coverage
retain the older file redactor. This does not migrate or remove files or restrict OS file access.

This is text filtering, not containment. Do not assume coverage of transformed, split or
encoded copies, images, interactive terminal passthrough or earlier disclosures. Old hosts
without the native matcher cannot enforce sealed masks. Existing provider, signing and MCP
broker credentials have not been migrated by this change. Never reset a locked vault to
activate masking. Verify a recovery path before migrating any real credential.

## Private strings: `/vault`

In a top-level operator chat, `/vault --add github` and `/vault --update github` prompt
privately. `/vault --list` and `/vault --show github` show names and a fixed mask only.
`/vault --remove github` requires retyping the name. Removal is local, not revocation.
`/vault github` prompts for an upsert, as does the window's password dialog (master only).
Inline `/vault github:value` and `/vault github value` are also accepted. Use private input
rather than inline syntax for significant whitespace. Never put values in tool arguments.

These controls store nonempty UTF-8 strings without NUL as Rust vault `string/<id>` entries.
IDs are 1–48 ASCII letters, digits, dots, underscores or hyphens, except `.` and `..`.
No file fallback, plaintext show, or shell destination exists for sealed strings. Legacy `.key`
files, their exact-value redaction and their existing references are separate and unchanged;
creating or removing a sealed entry does not change a same-named file. Code-mode references
are masked handles, not authorization to read a value.

For replication between signed-roster masters, pin the recipient's PQ key first. Explicitly
create a private encrypted bundle, transfer it privately, and import on the named recipient:

```
wa vault fleet share-string github --to recipient --out transfer.json
wa vault fleet import-string github transfer.json --from sender
```

Import requires the expected sender and ID, refuses existing entries and rejects replay even
after deletion. No classical fallback. Serialize changes to a vault across processes.

## Connector tokens: mcp entries (`/login/mcp/<name>`, `/mcp/<name>/...`)

A remote MCP connector's token lives in wa-vault, and the vault USES it; nothing reads it back
(C2 of mission mcp-creation-is-boring; `vault/wa_vault.py`, row `scripts/test-vault-mcp-route.py`).

**The door, `POST /login/mcp/<name>`** (proxy listener). Body `{value, upstream, header?, prefix?}`:
the BARE token, the upstream it is bound to (`https://host[:port]/path`; plain http only to loopback;
no user, query, fragment or dot segment), the header (default `Authorization`) and its prefix (default
`"Bearer "` for Authorization, empty otherwise). A pasted value that already starts with the prefix is
not prefixed twice.
- It answers only to a non-browser request: `Content-Type: application/json` (else 415
  `vault_door_json_only`), no `Origin` and no `Sec-Fetch-Site` (else 403 `vault_door_browser`), and
  a `Host` that is this loopback listener (`127.0.0.1|localhost|[::1]:<proxy port>`, else 403
  `vault_door_host`: DNS rebinding). A vault reached by another name refuses the door.
- Storage: `keys/mcp-<name>.<generation>.key` (0600, temp+rename). vault.json `_mcp.<name>` keeps
  only upstream, header, prefix, set_at and generation (+1 on every store). The store write is the
  commit point: the new generation's file first, then the store naming it, then the old file is
  deleted. A failed store write removes the new file and the old token keeps serving.
- A store that changes the upstream without a new value is refused (409 `vault_rebind_needs_value`):
  a stored token can never be moved to another host.
- The log names the entry only.

**The route, `/mcp/<name>/<path>`** (GET, POST, DELETE). The request must name the entry's generation
in `X-Wa-Vault-Generation` (428 `vault_generation_required` without it, 409 `vault_stale_generation`
when it differs; nothing is sent either way), so a rebind by anything that reaches the door is not
followed by a node that did not ask for it. The vault drops the node's credential headers
(`DROP_REQUEST`), the node's own copy of the bound header, every header carrying the placeholder
`wa-vault-brokered` and `Accept-Encoding`; it sets `Accept-Encoding: identity` and
`header: prefix + token` toward the bound upstream only (an empty path requests `/`), follows no
redirect, refuses an answer that comes back compressed anyway (502 `vault_upstream_encoded`) and
streams the rest back (SSE), with the token's bytes replaced by `[wa-vault: redacted]`. An absent
entry is 401 `vault_credential_absent` with `error.type == "wa_vault"`, so a client tells it from
the upstream's own 401.

**Status and removal.** `GET /status` (and the admin `/api/status`) lists each entry's name, upstream
host, set_at and generation - never a value. Removal is the operator's only:
`DELETE /api/mcp/<name>` on the admin listener, with the admin token and `expected_generation`; under
the store lock it removes the store entry and every key file of the entry. (The page itself has no
button for it yet.)

**Named residuals.**
- The door is reachable by the agent's shell: it can place or replace a token of its own
  (substitution, made visible by the generation), never read one or move a stored one.
- The redaction matches the token's exact bytes. An upstream that echoes it ENCODED (JSON `\/`,
  base64, percent-encoding, HTML entities) or only PART of it (`sk-abc...xyz`) is not redacted.
- The token lives in the vault's Python heap while it is used; a string cannot be wiped.
- The route has the door's Host check and refuses any `Origin` (403), so a DNS-rebound page cannot name
  the public generation and read an upstream answer. It does not refuse `Sec-Fetch-*`: Node's fetch,
  the real client, sends `Sec-Fetch-Mode: cors` (and no Origin, no Sec-Fetch-Site).

## Provider credential sharing (on demand, per key)

On a standalone node, `provider list` starts empty and the first verified import creates
`broker/providers-v1` in the same vault. No broker setup or extra prompt is needed.
This stores credentials for provider commands, not a change to the chat route.
A hosted broker takes precedence and does not inherit standalone credentials.

Optional standalone text chat: build `wa-vault` with `--features go-chat`, then run
`wa-vault go-chat --dir <vault-directory>` after importing OpenCode Go. One line per
turn, `/exit` to quit. Conversation history is in memory only. This uses DeepSeek
V4.1 Flash at the fixed OpenCode Go endpoint, not the agent or its tools. On static
musl builds without DNS, `WA_GO_RESOLVED_IP` can supply the system-resolved address
for opencode.ai; TLS still verifies that hostname.

Hosted provider credentials live in the single Rust vault under `broker/v1`; the trusted HTTP adapter
reaches that owner through `wa vault broker --stdio` (or `WA_VAULT_OWNER_LIB` when a cdylib is
installed) and never keeps its own key files. Any live node in the signed roster (guests included)
may be a source or recipient once its ML-KEM-768 key is pinned (`wa vault fleet pq-key` /
`pq-pin`).

```
wa vault provider list
wa vault provider share opencode-go --to apps-vnic          # or anthropic-api | mcp:<name>
wa vault provider share mcp:colmeio-cloud --to mail --out bundle.json
wa vault provider import bundle.json --from avell
```

`share` seals the selected value plus its non-secret binding (for MCP entries: upstream, header,
prefix) to the target node's hybrid X25519 + ML-KEM-768 key, signed by the sender's roster key.
With no `--out` it delivers the encrypted bundle over the node's `wa call <node> bash` capability
and imports it there; `--out` writes the bundle for any private transfer. `import` verifies the
signed roster, sender, target and bundle, then atomically updates the local broker state (provider
key/generation or MCP generation and binding) and bumps the generation so the running adapter picks
it up. Explicit re-sharing is an on-demand rotation; an older bundle is refused
(`provider_share_superseded`). `release-signing` and Anthropic OAuth accounts are never shareable.
A fresh node initializes owner mode with `python3 wa_vault.py --init-owner` (or stages an existing
legacy directory with `--stage-owner`).

## Offline broker staging (Linux, opt-in; not an automatic service upgrade)

`vault/wa_vault.py` can use the in-process Rust `wa-vault` library instead of writing
credential files. In this mode `broker/v1` holds the encrypted metadata and current
provider, MCP and OAuth values. `broker/release-signing` is sign-only. Generic vault
commands cannot reveal, replace or remove these entries. The HTTP adapter is trusted:
it receives individual credentials for outbound requests. Keep its process, library,
volume, admin token and unlock material inaccessible to the node and its tools.

Synthetic proof from the checkout, with an isolated Cargo target:

```sh
cargo build --manifest-path rust/Cargo.toml --locked --offline -p wa-vault --lib --bin wa-vault
python3 -I -B scripts/test-vault.py --owner-build "${CARGO_TARGET_DIR:-rust/target}/debug"
```

The fixture runs `--stage-owner <stopped-source>` with a new, empty `WA_VAULT_DATA`,
a separate `WASM_AGENT_VAULT_DIR` with an existing durable root and an absolute
`WA_VAULT_OWNER_LIB` pointing at the trusted `libwa_vault.so`. Use private directories
and the same private service admin token on restart. No secrets go on the command line.
Staging refuses unspent signing backups, unknown files, missing live generations and
conflicts. It verifies the reopened snapshot before publishing a nonsecret identity
receipt. An incomplete destination is not a working service: reconcile before retrying
in another empty directory. Never delete the marker directory or overwrite a source.
A migrated directory refuses legacy startup. Unmigrated installations are unchanged.

Only the service operator may switch directories after verifying independent recovery.
The source is **not** retired by staging. Rollback after new writes requires reconciliation,
not restarting a stale store. Admin token changes and release key creation or rotation
require separate operator work; do not use this mode as a transparent upgrade.

Before adding the provider auth header the adapter checks uncompressed JSON against
current broker credentials. Matching string fields become `[...masked]`; sensitive
routes, headers or field names are refused. This is an extra check, not a way to give
the node broker keys. The private ABI limits requests to 8 MiB and replies to about
4 MiB; larger requests fail closed. It does not protect arbitrary encodings or splits.

## Production prerequisites (coordinator/operator only)

Provision a **durable isolated** vault service from this source (`python vault/wa_vault.py`, or
`vault/Dockerfile`), a private persistent volume, proxy reachability from the node, and an
operator-only admin listener/HTTPS origin. Supply `WA_VAULT_ADMIN_TOKEN` through the vault's
private service secret configuration, never through the node or model. The runtime/volume/admin
secret must not be readable/mountable by the agent. Same-user Windows files/ACLs are **not** a
strong isolation boundary. A local synthetic fixture is not a production deployment.
Do not reuse a disposable benchmark service/store. Live service discovery/provisioning,
credential migration, restarts and installed UI publication belong to the coordinator.

Configure the nonsecret operator URL on the node and the exact parent browser origin on
this isolated vault service before the user test. Example nonsecret configuration:

```text
# NODE service (explicitly approved Go route only)
WASM_AGENT_OPENCODE_GO_VAULT_URL=<fixed-proxy-origin>
WASM_AGENT_VAULT_OPERATOR_URL=<separate-operator-admin-origin>
# VAULT service only
WA_VAULT_ADMIN_ORIGIN=<exact-admin-origin>
WA_VAULT_EMBED_PARENT_ORIGIN=<exact-node-browser-origin-no-trailing-slash>
```

Keep `WA_VAULT_ADMIN_TOKEN` in private vault service secret configuration, not these node
settings or command arguments. Proxy/admin origins must independently prove the same
persistent `/identity`; expose `/embed/go`, `/embed/config`, `/embed-go.js` and `/embed-go.css`
through the exact admin HTTPS origin without redirects, not through the node. This supports
one explicitly configured embedding parent per deployment. A framing/TLS/identity/source
failure is visible and disables entry; it is not permission to relax origins or copy tokens.
The worker does not provision/register services or bypass unavailable cloud capabilities.
An authorized isolated/cloud operator terminal may be required for actual deployment.

## Guarded Go migration (operator-only helper)

**Do not run against live credentials from an inference worker.** Run in the authorized operator
context, with the same effective service environment and the actual configured env source.
The helper mirrors native per-variable process-over-file loading and Go alias precedence:
`WASM_AGENT_LLM_API_KEY`, then `OPENCODE_GO_API_KEY`, then `OPENAI_API_KEY`. File parsing matches
`wa-host`'s first-entry, trim/quote-edge contract, not shell expansion. If a service launcher uses
another `.env`, explicitly supply that actual source and its effective exported environment.
The operator must confirm the intended Go source; non-Go upstreams refuse import.

Use public origins/paths only (replace placeholders; no secret command-line values):

```text
python scripts/migrate-go-vault.py --check --env-file <actual-env-file> --vault-url <proxy-origin>
python scripts/migrate-go-vault.py --apply --confirm-go-source --env-file <actual-env-file> --vault-url <proxy-origin> --admin-url <operator-origin> --journal <private-nonsecret-journal.json>
python scripts/migrate-go-vault.py --reconcile --confirm-go-source --env-file <actual-env-file> --vault-url <proxy-origin> --admin-url <operator-origin> --journal <same-journal.json> --node-url <actual-node-origin>
```

`--check` returns only source path/variable name/presence, route and readiness metadata.
Apply prompts through `getpass` for operator authorization, refuses an already-configured vault,
persists a nonsecret `sending` journal before its one key write, reads exact operation/generation,
and configures **only Go's** vault origin. It retains all legacy key entries at this stage.
No plaintext backup is made. An unknown send leaves the original source and journal intact;
run reconcile, never rerun apply or delete its journal to retry.

After an idle-safe coordinator service configuration/update makes that route effective,
reconcile prompts privately for vault authorization and (if needed) the node UI session.
It requires exact node source/URL/generation readback and unchanged source-file identity/stamps
before retiring dedicated Go file aliases. Changed/stale/unknown evidence refuses deletion.
`OPENAI_API_KEY` is generic and is **never deleted implicitly**; process/service environment
aliases cannot be deleted by a file helper. The coordinator must explicitly retire those after
verification and confirm that unrelated providers do not need them. Do not claim plaintext
retirement until both file and service/process sources are actually retired.
The journal contains opaque IDs and nonsecret source metadata, never values or key hashes.
Source stamps protect accidental concurrent edits, not a malicious same-user attacker.

## User test after coordinator installation/setup

1. Type `/provider`; verify both friendly routes and actual source/state.
2. In OpenCode Go's embedded private box, verify destination origin/vault identity; select Go separately only if desired.
3. Enroll using the box's dedicated private operator-token password field.
4. Paste the operator-generated **new Go key** into the box's password key field; click **Save to vault** once.
5. Read the exact committed outcome; cancel entry or reconcile an unknown outcome rather than
   resubmitting. No model test is performed by Save.
6. Return to chat and explicitly send a new turn when wanted. Same-workspace monthly quota
   may still fail. No previous failed request is automatically replayed.

`python scripts/test-vault-embed.py` adds real HTTP durable prepare/save/cancel/restart,
origin/CSP/authorization/scope/CAS and ambiguous-send proof. `node
scripts/test-provider-inline-browser.cjs <fresh-evidence>` adds the actual staged parent plus
real cross-origin frame/HTTP interaction, synthetic paste/save, parent non-disclosure,
forged/stale events, scope/busy/close/reload, TLS/identity/setup refusal and old-UI causal
negative. This is synthetic functionality proof, **not live secure provisioning**.

## Focused synthetic proof

`python scripts/test-vault.py` uses real vault HTTP/fake upstreams, first-login/operator/CAS/
origin boundaries, no-readback, refresh/no-replay and private env migration/reconciliation.
`scripts/test-provider-management.cjs <candidate>` and
`scripts/test-provider-recovery-regressions.cjs <candidate>` run source + standalone embedding,
CLI/device/scope/generation/cancel/unknown and existing auth/recovery contracts in private homes.
`scripts/test-provider-management-ui.cjs <fresh-evidence>` renders both staged surfaces in real
Chromium, checks password/cancel/single-flight/no-persistence/error and a causal negative.
Then run `scripts/test-ui.ps1` once after focused UI passes and inspect screenshots.
No paid provider call, actual account login, live migration or release gate is implied.

### A test fixture is never answered by the operator's vault

The vault wins over `WASM_AGENT_LLM_BASE_URL` and every other provider variable on purpose (see
"Credential sources" above), so a test process that inherits `WASM_AGENT_VAULT_URL` is routed to the
operator's real provider no matter what endpoint its fixture named. Measured on a node (11/11,
speed.log): a fixture set a dead port as its base URL, the child inherited the session's vault URL, and
the call went to the operator's provider with their credentials - `reasoning text looks like a real
model` was the only clue.

Three rules, each with the row that enforces it:

- **The runner removes the variables.** `scripts/fast.sh` unsets `WASM_AGENT_VAULT_URL`,
  `WASM_AGENT_VAULT_DIR`, `WASM_AGENT_VAULT_KEYSTORE` and `WASM_AGENT_VAULT_PASSPHRASE` before any row,
  cargo test or node check is spawned, and hands the names to each Lua row as `WA_FAST_CLEARED`.
  `scripts/test-fast-row-environment.lua` fails by name if a row still sees one - the promise is checked
  from inside the node, not trusted in the runner.
- **A fixture clears them itself.** `scripts/lib/test-provider.lua` installs a getenv that always answers
  nil for every vault variable, then the fixture's own values, then the real environment; in JavaScript,
  `delete ENV.WASM_AGENT_VAULT_URL` (and the sibling names) on the child's environment, as
  `scripts/test-cli-scripted.mjs` does.
- **A row reached by hand refuses.** Run inside a node session, a fixture row sees a vault; then
  `test-provider.lua`'s `refuse_vault` fails it with `fixture_provider_vault_url` naming the variable and
  the runner, instead of passing quietly on the operator's provider.

`scripts/test-fixture-provider-isolation.lua` proves the precedence itself through the real provider and
vault modules - the leak with a passthrough getenv, the cure with the fixture getenv, the refusal by name.

## The vault as a component: `wa vault` and the kernel keystore

The rest of this document is the *provider* vault (`wa-vault`, a separate service behind fixed proxy
routes). This section is the other half of the same idea, built for "everything as a component" on WASI
0.3: a **vault component** that holds the operator's secrets, signs with the fleet's ed25519 key, rotates,
revokes and keeps a hash-chained audit - and a **kernel keystore** that is the only thing holding a key.

### Two capabilities, and neither of them is a key

| where | code | what it may do |
| --- | --- | --- |
| the kernel, in-process | `rust/wa-keystore` (`wa:kernel/keystore`) | create/wrap/unwrap the root data key; `seal`/`open` a blob under a **namespace** the host binds and a `context` that becomes the associated data |
| the vault engine | `rust/wa-vault` | entries, rotation, audit, ed25519 signing - it never sees the root key, only `seal`/`open` |
| the operator's terminal | `wa vault ...`, `rust/wa-vault/src/cli.rs` | the same engine, over 0600 files in the vault directory |

The root key is 32 bytes, created once per vault directory and stored **wrapped** by the strongest
protection the host has, in this order: Windows **DPAPI** (user scope, `CryptProtectData`, no passphrase,
no prompt), the **Linux kernel keyring** (`add_key`/`keyctl` in the user keyring; the file then holds an
XChaCha20-Poly1305 blob only that key opens), or - where neither is available, e.g. a restricted container
or an unsupported architecture - a 0600 file sealed with a key derived by **Argon2id** from an operator
passphrase (`WASM_AGENT_VAULT_PASSPHRASE`). Which one is in use is reported, never assumed: `wa vault
status` prints `protection: dpapi|keyring|passphrase`, and an unknown `WASM_AGENT_VAULT_KEYSTORE` value is a
refusal rather than a silent downgrade. TPM 2.0 is reached through `systemd-creds --user` as an extra
key slot, not as this primary protection (no `tss-esapi` crate builds offline here): see "Key slots" below.

Which protection is in use is a **fact about the file, not about the process that opens it**. The wrapped
root is 89 bytes when the passphrase file wrote it (16-byte Argon2id salt in front) and 73 bytes when the
kernel keyring did (`version || nonce || ciphertext+tag`), so `Keystore::open` reads the shape and uses
that protection; the environment only decides the protection of a **new** root key, and when an explicit
`WASM_AGENT_VAULT_KEYSTORE` disagrees with the file the file wins and one line says so
(`vault: keystore_protection_from_file:passphrase, so WASM_AGENT_VAULT_KEYSTORE=keyring is ignored`).
Choosing it per process instead was a real defect: the kernel keyring is mutable machine state, so one
`wa vault` command could write a keyring-wrapped root and the next, on a host whose keyring had since become
unusable, read it with the passphrase cipher and answer `sealed_blob_version_unknown` about a file nobody
had touched (measured on wa-desktop, 13/11).

Linux keeps new wrapping keys in **one user-keyring entry per node/uid**
(`wa-keystore-cache-v2`), shared across WA processes but lost on reboot. The entry is not a
shared vault key. Each canonical vault directory has an independent random 32-byte wrapping
key; roots, slot files, AEAD and durable recovery requirements are unchanged. `vault lock`
removes only that directory's row, unlinking the entry if empty. Legacy `wa-keystore-v1:*`
entries are read in place. Stop old writers first: they cannot read v2. On Linux x86_64
or aarch64, run `wa vault migrate-keyring` for one vault, supplying its enrolled passphrase
(or use `--recovery-code` for an enrolled code; `--stdin` accepts one line). A keyring-only
vault must enroll human recovery first. The command verifies both wraps against the same
root, copies the key without changing the vault files, checks the entire cache readback,
then unlinks only the verified legacy serial. No bulk cleanup. EDQUOT refuses migration
without freeing the old key first. After interruption, identical copies still open but
lock refuses: rerun migration with the same proof. Conflicting copies are never reconciled
automatically.

The v2 payload is `WAK2`, 1–128 fixed records (SHA-256 of canonical path bytes, wrapping key),
then SHA-256 of the preceding bytes (8,228 bytes maximum). The checksum detects accidental
corruption, not a malicious same-uid writer. Invalid or duplicate records and overflow refuse
without eviction or reset. Normal explicit fallback and recovery policy still applies.
Readers and writers lock the Linux user namespace inode (`/proc/self/ns/user`) through
readback; unavailable locking or contention beyond three seconds refuses cache access.

The kernel keyring is **per uid with a hard, shared budget** — `kernel.keys.maxkeys` 200 and `maxbytes`
20000 for a non-root user — and every entry costs, so this module's rule is that an entry it creates for a
probe is released (`KEYCTL_UNLINK`), never merely invalidated: `KEYCTL_INVALIDATE` keeps the quota charged
(the entry is listed as `I--Q---` for hours), and 199/200 charged keys is a machine where `add_key` answers
EDQUOT. A real refusal is a value, not a dead end: with a passphrase configured the keystore takes the
sealed file and says so once (`vault: keystore_keyring_refused:edquot, using the passphrase file`); with no
passphrase the answer is the refusal it always was (`keystore_keyring_unavailable`). Tests must not leave permanent charges:
a row pins `WASM_AGENT_VAULT_KEYSTORE=passphrase` when its subject is the
sealed file. A passphrase alone does **not** pin it. Private slot and refusal rings are linked to the
process, not the session. The CLI slot row needs cross-process user keys and locks both scratch vaults
on exit. All real rings still need uid quota: for EDQUOT inspect the last two fields of the uid's
`/proc/key-users` row (keys and bytes charged/limit); retry under an isolated uid with headroom.
A failed allocation is not evidence that kernel coverage passed.

### Key slots: the root key survives a reboot

Measured on avell (14/12): `~/.wasm-agent/vault/root-key.wrap` was 73 bytes - keyring-wrapped only - and the
06:29 reboot wiped the kernel user keyring, so the only key that could open it was gone and every open answered
`sealed_blob_refused`. The kernel keyring is a **fast path, not a protection that outlives the machine's uptime**.

The keystore now keeps LUKS-like **key slots** (`rust/wa-keystore/src/slots.rs`): independent wraps of the SAME
32-byte root key. Adding or removing a slot never changes the root, so no entry is re-encrypted. The manifest
`root-key.slots` is non-secret (`slot <id> <kind> <file> <created> <last_used>` plus `root_id`, a one-way
fingerprint so a slot copied from another vault is refused as `root_mismatch`).

| kind | unwrapping key | survives reboot | needs a human |
| --- | --- | --- | --- |
| `keyring` | kernel user keyring (`root-key.wrap`) | no | no |
| `tpm2` | `systemd-creds --user --with-key=host+tpm2 --name=wa-vault-root` (`slot-<id>.cred`) | yes | no |
| `host` | `systemd-creds --user --with-key=host` - for a host with no TPM; weaker (bound to `/var/lib/systemd/credential.secret`) | yes | no |
| `file` | a random 256-bit key in the same 0600 slot file, ahead of the sealed root (`slot-<id>.wrap`, 105 bytes) - portable to any OS or device, Termux/Android included | yes | no |
| `passphrase` | Argon2id (64 MiB, 3 passes) of an operator passphrase (`slot-<id>.wrap`) | yes | yes |
| `recovery` | HKDF of a 160-bit code printed ONCE, `XXXX-XXXX-...` (9 groups, base32, 20-bit checksum) | yes | yes |

`--user` is required: measured with systemd 262, `--user --with-key=tpm2` is refused (`Selected key not
available in --uid= scoped mode`), `--user --with-key=host+tpm2` round-trips in ~0.25 s, a credential made with
`--user` does not decrypt without it (`Scope mismatch`), and one made for another `--name` does not decrypt
(`Name in credential doesn't match expectations`). `systemd-creds` binds TPM PCR 7 by default: a Secure Boot
policy change can make a `tpm2` slot refuse, which is exactly why a new vault also gets a recovery code.

**Open order**: keyring, then `dpapi`/`tpm2`/`host`/`file`, then - only when a passphrase (`WASM_AGENT_VAULT_PASSPHRASE`,
or `wa vault unlock`) or a recovery code (`wa vault unlock --recovery-code` / `recover`) was supplied - the human
slots. When the keyring slot failed and another slot opened, the keyring slot is **re-seeded** (atomic rewrite),
once, with one note (`vault: keyring_reseeded_from:tpm2-ab12 (the keyring slot was keyring_key_lost)`). Opening no
longer creates a keyring key when the entry is absent (the old path planted a junk key and answered
`sealed_blob_refused` for an intact file). When nothing opens the refusal is named:

* `vault_locked_after_reboot: the keyring slot was lost (reboot) and no automatic slot is enrolled; run wa vault unlock`
* `vault_keyring_lost_no_durable_slot: ... see wa vault reinit --i-understand-the-old-entries-are-lost`
* `passphrase_refused`, `recovery_code_refused`, `recovery_code_malformed` (the checksum caught a typo)
* `vault_locked: no slot opened (<id>=<reason>, ...); run wa vault unlock`

**Commands**: `wa vault status` (slots, `keyring key: present|lost`, `tpm2: available|absent:<why>`, a WARNING when
only the keyring slot exists; never a value, never unlocks or creates), `wa vault init [--no-recovery]`,
`wa vault unlock [--recovery-code] [--stdin]`, `wa vault recover --recovery-code`, `wa vault lock` (drops this
vault's keyring key - what a reboot does; refused with no durable slot), `wa vault slot add
tpm2|host|file|passphrase|recovery|keyring`, `wa vault slot remove <id>` (refuses the last durable slot and the
`root-key.wrap` slot), `wa vault reinit --i-understand-the-old-entries-are-lost`. A passphrase or code is read from
the terminal with echo off, or from stdin - never an argument; a recovery code is never read from the environment.

**A new vault** (no forced `WASM_AGENT_VAULT_KEYSTORE`) gets keyring + `tpm2` where `systemd-creds` round-trips
(+ `passphrase` when `WASM_AGENT_VAULT_PASSPHRASE` is set); `wa vault init` also enrolls `recovery` and prints the
code once. An implicit creation (first `wa vault set`, the kernel runtime) prints no code - it cannot know a person
is reading - and refuses with `vault_creation_refused_no_durable_slot` rather than publishing a volatile-only root.
`WASM_AGENT_VAULT_AUTO_TPM2=off` skips the automatic tpm2 enrollment. A forced protection keeps the old
single-file layout. `root-key.wrap` stays the keyring slot, so a build from before slots still opens the vault
while the keyring key is present.

### Vault readiness

`wa vault ensure [--check] [--json]` never prompts or emits credentials. `--check` does not
write, create, or reseed a keyring. Without it, the CLI holds the vault lease and creates a
new, independent root only in an empty vault. It uses the usual durable methods above or
Windows user-scope DPAPI. There is no automatic downgrade to a host-only key. Android/Termux
uses a private passphrase and recovery, not an assumed Android Keystore integration. A host with no
keyring, DPAPI or systemd-creds (Termux/Android included) gets a no-human slot only by the explicit
`wa vault slot add file`: a random wrapping key in a 0600 file beside the sealed root. It is portable to
every OS and the weakest automatic slot - the OS account, the file mode and disk encryption are the
boundary - so it is never enrolled automatically.

| `state` | Meaning and action |
| --- | --- |
| `ready` | A durable wrap actually opened, independently of the volatile cache. `automatic: true` means no human secret was needed. A verified supplied passphrase is not a promise of unattended unlock. |
| `owner_required` | Human protection is structurally present but unverified. Check the saved secret privately; presence cannot prove an offline recovery code works. |
| `keyring_only` | The volatile key still opens the root. **Before reboot** run `wa vault slot add recovery` in a private terminal and save the code offline. |
| `missing` | No vault. If unattended enrollment cannot run, use `wa vault init` privately and save the code offline. |
| `locked`, `vault_incomplete`, `vault_invalid`, `vault_durable_unverified` | Preserve existing files. Inspect `wa vault status` and the configured machine or owner unlock path; never reinitialize to make health green. |
| `vault_busy` | Another writer or an unavailable lease. Retry after the transaction. |

Exit zero means provisioned (`ready` or `owner_required`), **not** necessarily verified.
Other outcomes are nonzero. `action` is `created`, `enrolled`, or `none`. An accessible
legacy keyring-only vault can gain an enabled TPM2 slot or an explicitly provided passphrase
slot. The new wrap must return the original key before its manifest is committed. An existing
durable layout is never rewritten by this check, even if damaged. No entry is re-encrypted.

`wa serve` checks once after binding, outside the request path. The node-wide `/health.vault`
boot snapshot may initially say `checking`; scratch runs (`WASM_AGENT_MANAGED=0` or
`WA_TEST_VAULT_ROOT`) report `skipped`. Polls never open or create a vault. A failed check
leaves recovery reachable. Use the CLI for current state after a repair.

**Migration.** A keyring-only vault whose key is still present: `wa vault slot add tpm2` (no human) and
`wa vault slot add recovery` (store the printed code offline), optionally `wa vault slot add passphrase`. A vault
whose keyring key is ALREADY lost has no cryptographic recovery - the root key existed only under the wiped key.
`wa vault reinit --i-understand-the-old-entries-are-lost` renames the whole directory to `<dir>.lost-<unix-ts>`
(nothing is deleted) and creates a fresh vault with keyring + tpm2 + recovery; the entries must then be set again
from their sources. It refuses while the vault opens and while any durable slot exists (then use `unlock`/`recover`).

Guests stay outside the vault (`lua/core/secret_guard.lua` is unchanged); a master's top-level sessions run as the
same uid, so once one process has opened (or re-seeded) the keyring slot, every one of them takes the fast path.
Proof: `wa-keystore`'s `slot_tests` (private keyrings, never the user keyring) and `scripts/test-vault-slots.sh`
(the real binary on scratch vault dirs; tpm2 skips by name without a TPM).

Linux test isolation: `fast.sh` and `test.sh` set `WA_TEST_VAULT_ROOT` to their private run
folder and generate a throwaway sealed-file passphrase there. Never set this on a node. Automatic
scratch creation checks canonical containment and refuses an escape; explicitly pinned sealed-file
fixtures keep their own credentials. Implicit component and runner lookups do not initialize missing
vaults. The real CLI slot row clears the scratch override and shares a per-uid fixture lock with the
Rust kernel tests. Release the first wrapping key before starting the next fixture: even after unlink,
kernel garbage collection can lag and the uid can still hit EDQUOT. Never clear the user's ring.

A component is given `seal(context, plaintext)` and `open(context, sealed)` and nothing else: no key
material crosses the seam in either direction, and the namespace is not an argument (the kernel binds it
before the interface is linked). That is what makes "the root key never leaves the kernel" true at the
interface rather than only in the prose.

### Entries

An entry is `name -> value`, `value` sealed with **XChaCha20-Poly1305**, a random 24-byte nonce per version
and AAD `vault-entry-v1|<kind>|<name>|<version>`. Metadata - `kind: secret|ed25519`, `version`, `created`,
`rotated_at`, `owner` (`kernel` or `operator:<name>`), `allowed` (actor ids that may sign) - is what `list`
answers; a value is not in it, and `list` has no field a value could ride in.

| operation | who may call it | what it answers |
| --- | --- | --- |
| `set` / `rotate` / `delete` / `import-ed25519` | the kernel, the operator | metadata |
| `list` / `show` | anyone allowed to talk to the vault | names and metadata |
| `use_by_ref` | **the kernel only**, no grant exists | the value, for one credential header |
| `reveal` | a component **only** with a `vault.reveal` grant naming it and the entry; kernel and operator are the vault's owners | the value |
| `sign` | a `kind: ed25519` entry, for the owner, the kernel, or an actor in `allowed` | a 64-byte signature |
| `public-key` | anyone | the public half (public data) |

`sign` is the only operation that opens an ed25519 seed, and it opens it for the length of one signature.
There is no `export`: an entry of kind `ed25519` cannot be turned back into a file through this vault.

**Rotation** writes a new live version (a new nonce, a new version in the AAD) and keeps the previous one
readable until `rotated_at + window` (default 7 days, `VaultOptions::rotation_window_s`). After the window
`purge_expired` **destroys** the old material rather than hiding it - at open, and on the next rotate - and
records a `destroy` line in the audit. A client pinned to the old generation keeps working through the
change; the operator can prove what happened afterwards.

### The audit chain

Every operation appends one line, and every line is a link:

```text
vault-audit-v1|<prev_hash>|<seq>|<ts>|<actor>|<op>|<name>|<version>|<result>
```

`hash` is SHA-256 of exactly those bytes, `prev_hash` is the previous line's hash, and the document keeps
`audit_head` (the last hash) so a **truncated** log is caught as well as an edited one. `seq` is 1-based
and must increase by one, so a deleted line is caught on the next line. The fields are names; `result` is
`ok` or `refused:<reason>`; the one `ok:` payload is the **public** key an `import-ed25519` produced.
`wa vault audit verify` recomputes the whole chain from the file and exits non-zero with the reason
(`audit_hash_mismatch:2`, `audit_seq_out_of_order:2`, `audit_head_mismatch`).

### `vault.reveal`, and the link-time half

```json
{ "vault": { "reveal": [ { "component": "wa-email", "entry": "smtp-password" } ] } }
```

Only the `vault` section is read here, and it is parsed strictly: `{"vault": {"reval": [...]}}` is an error
instead of a policy that silently grants nothing. `entry: "*"` is allowed; `component: "*"` is not
special-cased - write the component's name.

The policy is the *runtime* half. The link-time half is the tier table (`docs/WASI-INTERFACES.md`):
`wa:vault/reveal` is tier **C**, so a component that imports it is refused before it runs, whatever its
manifest says and whatever the policy grants. The reveal *interface* therefore names its own door in the
artifact's imports.

### Commands

```text
wa vault status | list | show <name> | set <name> [--kind secret|ed25519] [--from <path>|--stdin]
wa vault rotate <name> [--from <path>|--stdin] | delete <name> | reveal <name>
wa vault public-key <name> | sign <name> [--from <path>|--stdin]
wa vault import-ed25519 <name> --from <path> [--shred]
wa vault import-provider-keys --from <keys-dir>
wa vault audit verify | audit tail [--lines N]
```

`wa` dispatches these itself (`rust/wa-host/src/main.rs` → `wa_capabilities::vault_cli::run_node`),
*before* the database, the graph index, the Lua interpreter and the ripgrep install are touched: a node
whose Lua tree is broken or whose database is locked still answers `wa vault list`. Until that
`command == "vault"` arm existed (it did not until 09/11, while the engine had shipped on 7f6a711b)
every node answered `unknown command: vault` and nothing was ever stored.

Two rules: a **value is never an argument** (only `--from`/`--stdin`, because a shell history, a process
listing and a terminal scrollback are all places a secret is copied to for free), and **only `reveal`
prints a value**. The directory is `--dir`, else `WASM_AGENT_VAULT_DIR`: the node binds the latter once at
startup to `<home>/.wasm-agent/vault`, so `wa vault …` and `wa fleet … --key vault:<name>` open the same
vault and neither guesses. The standalone `wa-vault` binary does not bind it and refuses an unset
directory, so a binary run from the wrong place cannot reach a vault by accident.

`import-ed25519` reads the file an operator actually has, and says which form it read: 32 raw bytes
(`raw-seed`), 64 hex characters (`hex-seed`), or the **pkcs8 hex** that `wa fleet keygen` and `node.key`
write (`pkcs8-hex`). A pkcs8 document's seed is accepted only when it re-derives that document's public
key, so an unrelated 32-byte window cannot be mistaken for it. The source file is **kept** unless
`--shred` is passed; then it is overwritten with zeros and removed *after* the entry verified, and the
command says plainly that on an SSD or a copy-on-write filesystem the original blocks may still hold the
bytes. The chain records the shred (`shred-source`, `wa vault audit tail`), which is the only place an
operator can read afterwards that the file is gone.

### Migration, and the fleet key

`wa vault import-provider-keys --from <keys-dir>` (and the node's first start) reads `*.key` files and puts
each one in the vault: a name that is already there **with the same value** is `kept` (that is what makes a
second start a no-op), a name that is there **with a different value** is `refused` and never overwritten,
and the source file is never touched. Both credential-aware service runners resolve `file_env` on each start
(`wa_kernel_runtime::vault_host::run_secrets`). For ordinary file grants a matching plain vault entry
wins before reading any file. Only an absent name or unconfigured node permits reading the file;
a configured but unavailable vault or a failed decryption stops the run. Explicit `vault:NAME`
references never fall back. See [service grants](SERVICE-COMPONENTS.md#sealed-service-credentials).

The **fleet key** can live in the vault: `wa vault import-ed25519 fleet --from <fleet.key> --shred`, then
`wa fleet sign|revoke|rotate|anchor ... --key vault:fleet` (`docs/MESH.md` §1) signs with the seed that never
leaves the vault. Rotating the fleet key is `wa fleet rotate`; the old key is destroyed with
`wa vault delete` **after** every node confirms the new one.

### Fleet SSH recovery: `wa vault fleet` and `wa ssh`

The deterministic way into a node whose `wa` is down (13/12: nextcloud's node died after an install, the
mesh could not reach it, and no node had an SSH route to it). Operator policy, 14/12: **every master has SSH
to every other master and every guest; a guest has no SSH by default and no access to the collective
vault.** Code: `rust/wa-vault/src/fleet.rs` (records, roles, grants) and `rust/wa-vault/src/ssh.rs` (the
run); rows: `scripts/test-fleet-ssh.sh`.

**Roles are read, never passed.** This node's role and every target's role come from `wa nodes --json` (the
rendezvous-verified role `wa nodes` prints; `master`/`admin` is a master, anything else - including no role
- is a guest). No command takes a `--role`.

**Entries.** `ssh/<node>` holds the recovery private key(s) for one target: `ssh-mldsa44-ed25519` (hybrid
ML-DSA-44 + Ed25519) when this host's `ssh-keygen` makes one, and always `ssh-ed25519`, so a target whose
sshd lacks PQ signatures works today and rotates to PQ later without re-enrolling. Keys are generated by
`ssh-keygen` in a 0700 scratch directory, read into zeroizing memory, sealed, and the file is shredded.
`fleet/registry` (also sealed, so editing it is an AEAD failure rather than a new grant) holds the
non-secret record: role, endpoint, KEX policy, auth decision, key types and fingerprints, pinned host key,
`enrolled_at`, `enrolled_by`, `held_by`, grants. Nothing prints a private value.

**Post-quantum.** KEX is pinned to `mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com`.
Enrollment probes the target first (no identity offered, every auth method off) and reads from ssh's own
debug log the negotiated KEX, the host key (pinned), and `server-sig-algs`. No PQ KEX -> `kex_not_post_quantum`
and no key is made, unless `--allow-classical-kex` records the exception (then every `wa ssh` prints one
`WARNING` line). Auth is `pq` when the target announces `ssh-mldsa44-ed25519`; otherwise `classical (target
sshd lacks PQ signatures)`; an unreachable target is enrolled `unprobed` (PQ offered first, host key pinned
at the first `wa ssh` - trust on first use, printed).

**Use by reference.** `wa ssh <node> [-- <cmd>]`: a per-run `ssh-agent` in a 0700 scratch dir; the key goes
only into `ssh-add -`'s stdin; ssh gets an empty environment plus `PATH`, `TERM`, `LANG` and `SSH_AUTH_SOCK`,
`-F /dev/null`, `IdentitiesOnly=yes` with the PUBLIC half as `IdentityFile`, the pinned known_hosts line
(`StrictHostKeyChecking=yes`), the pinned KEX. The agent is killed and the directory removed afterwards.
First line (stderr): `wa ssh <node>: kex <negotiated> (post-quantum|CLASSICAL), key <type> <fp>, host key ...`.
Refusals by name: `fleet_entry_missing`, `endpoint_unknown`, `vault_sealed`, `kex_not_post_quantum`,
`guest_no_ssh`, `host_key_mismatch` (never auto-trusted), `auth_refused`, `unreachable`, `roster_unavailable`.
`secret_guard` is unchanged and is gone THROUGH: `wa ssh <node> -- <cmd>` names no secret root, so a master's
bash runs it (`scripts/test-secret-guard.lua`).

**Guests.** `wa ssh` on a guest is refused (`guest_no_ssh`) unless a grant for exactly (this guest, that
target) is recorded in the guest's own vault: the operator runs `wa vault fleet grant <guest> <target>` ON
that guest (a guest may only name itself; on a master the same command records the decision in the master's
registry, which does not reach the guest until sync lands), then `wa vault fleet enroll <target> ...` there.
`wa vault fleet revoke <guest> <target>` removes the grant and the granted entry. `fleet enroll` on a guest without a grant, and `fleet share ... --to <guest>`, are refused
`guest_not_vault_member`. A granted guest's key is a separate `ssh/<target>` with comment
`wa-fleet-recovery <target> grant:<guest>`, never a copy of a master's.

**Sync between masters** (`rust/wa-vault/src/fleet_sync.rs`). Enrol a target on one master, then
`wa vault fleet share <node> --to <master> --out <file>` and, on that master, `wa vault fleet import <file>`:
`ssh/<node>` and its record are re-sealed in the receiver's own vault and `wa ssh <node>` works there. The
bundle (`wa-fleet-share-v2`, mode 0600) is sealed with a **hybrid KEM** to the receiver: X25519 to its
**mesh identity** (the ed25519 `public_key` the signed mesh roster carries for it; ephemeral key per bundle)
AND ML-KEM-768 (FIPS 203, RustCrypto `ml-kem` 0.3.8) to its pinned ML-KEM key; the content key is
`SHA-256(domain | X25519 secret | ML-KEM secret | epk | mesh key | ML-KEM key hash | ML-KEM ciphertext)`, so
the bundle stays confidential if EITHER holds (XChaCha20-Poly1305, header as AAD). It is signed with the
sender's `node.key`. Only that node's `node.key` opens it; the file, a guest or the relay carrying it see
ciphertext. **Roles and keys for share, import, pq-key and pq-pin come from the signed mesh roster**
(`mesh-roster.json`, verified against the fleet key the node's `policy.json` pins as `mesh.roster_key`,
docs/MESH.md section 1; `WASM_AGENT_MESH_ROSTER`/`WA_GRANT_POLICY` as wa-mesh resolves them), never from
`wa nodes --json` alone: that list is the rendezvous' unsigned `/nodes` answer, and nothing overlays the signed
roster onto it, so a rendezvous could otherwise hand out its own key for a master and receive the bundle. The
signed roster carries levels, not roles: a live node at level 0-1 is a master, 2 and below a guest (the levels
MESH.md section 1 assigns). The rendezvous answer is cross-checked against it and every disagreement refuses:
no pinned key or no roster installed -> `roster_unsigned`; a roster that does not verify ->
`roster_unverified:<why>`/`roster_expired`; a peer whose rendezvous key or role differs from the signed one, or
that the signed roster does not name or has revoked -> `roster_disagrees:<node> <why>`; this node absent,
revoked, given another role, or holding a `node.key` the signed roster does not name ->
`roster_disagrees:<this node> ...`. **The ML-KEM key is pinned, not in the roster:** the signed roster has no
field for it (adding 1184 bytes per node would change the wa-mesh roster format, another owner). The receiver
derives it from its own `node.key` seed (`SHA-512("wa-fleet-mlkem768-seed-v1" | seed)`, no second secret file)
and exports it once, signed by its node key (`wa vault fleet pq-key --out <file>`; refused unless this node's
`node.key` is the signed roster's key for a master); the sender runs `wa vault fleet pq-pin <file>`, which pins
it only if the signer is the **signed** roster's key for a master the rendezvous does not contradict
(`pq_key_unverified`, `pq_key_tampered`, `roster_unsigned`, `roster_disagrees`). A rendezvous therefore cannot
substitute an ML-KEM key: it would need that master's `node.key` to sign one, and every share re-checks that the
pin's node key is still the signed roster's key for the peer. The file carrying the pq-key is trusted for
nothing but its signature. No pin -> `peer_pq_key_unpinned` (never a classical fallback); a pin under a mesh key
the signed roster no longer carries -> `peer_pq_key_stale`. A `wa-fleet-share-v1` (X25519-only) bundle is
refused (`bundle_classical_v1`) unless `import --allow-classical-v1`, which accepts it with a `WARNING` line on
stderr and audits `ok:classical-v1`; nothing writes v1 any more. Both ends then fail closed: sender or receiver
not a master -> `guest_not_vault_member`; no key -> `peer_key_unknown`; another node's bundle ->
`bundle_not_for_this_node`; a sender key that is not the signed roster's -> `bundle_sender_unverified`; any
changed byte -> `bundle_tampered`. The roster's revision is not compared with a previously seen one - nothing on the read path does
(`refuse_if_not_newer` in wa-mesh-core has no production caller) - so a rolled-back but validly signed and
unexpired roster is accepted by this check: the rollback protection is who can write `mesh-roster.json`.
`--out` (share and pq-key) is created new with mode 0600: an existing path or a symlink is refused
(`bundle_exists`), and the registry records the holder (or drops it, for `--revoke`) and audits `ok` only after
the file was written; a failed write audits `failed:<reason>`. An import never overwrites an `ssh/<node>` this
vault holds without a fleet record (`fleet_entry_unregistered`). `--revoke` makes a
signed revocation: the receiver deletes its synced copy and keeps a per-target tombstone, so replaying an
older share answers `bundle_superseded`. Import is idempotent (`already held`), never replaces the
receiver's own enrollment (`kept`), and every share, receive and refusal is an audit line (`fleet-share`,
`fleet-share-revoke`, `fleet-receive`, `fleet-receive-revoke`). The authorized_keys line keeps
`by:<enrolling master>`, so removing it on the target revokes every master's copy at once. Limits: the
signatures (bundle, pq-key) are ed25519, so a quantum attacker could forge them - confidentiality against
harvest-now-decrypt-later is what v2 buys, not PQ authentication (see the inventory below); and the file
is the transport - carrying bundles automatically over the mesh is the next slice. Honest boundary: the
agent runs as the same OS user as the vault, so roles and grants are enforced by these commands, not by
the OS.

```text
wa vault fleet enroll <node> --host <h> --user <u> [--port <p>] [--allow-classical-kex]
wa vault fleet list | grant <guest> <target> | revoke <guest> <target> | remove <node>
wa vault fleet pq-key --out <file>        # once, on each receiving master; then on the sender: wa vault fleet pq-pin <file>
wa vault fleet share <node> --to <master> --out <file> [--revoke]   # then on <master>: wa vault fleet import <file> [--allow-classical-v1]
wa vault fleet authorize --line '<public line>' [--file <authorized_keys>]   # on the target
wa ssh <node> [-- <command> ...]
```

**Enrolling this fleet** (masters avell, openclaw, work; guests apps-vnic, nextcloud, mail). On EACH master,
for every other node (host and user are the operator's - not recorded in this tree, except `openclaw.ohana`
in docs/EVOLUTION.md):

```text
# on avell
wa vault fleet enroll openclaw  --host openclaw.ohana --user <user>
wa vault fleet enroll work      --host <work-host>      --user <user>
wa vault fleet enroll apps-vnic --host <apps-vnic-host> --user <user>
wa vault fleet enroll mail      --host <mail-host>      --user <user>
wa vault fleet enroll nextcloud --host <nextcloud-host> --user <user>   # add --allow-classical-kex only if the
                                                                       # probe refuses kex_not_post_quantum
# on openclaw: the same for avell, work, apps-vnic, mail, nextcloud
# on work:     the same for avell, openclaw, apps-vnic, mail, nextcloud
```

Then, on each target, install every line the masters printed (once each, by hand or with
`wa vault fleet authorize --line '<line>'` run on the target), check with `wa vault fleet list`, and prove
with `wa ssh <node> -- true`. Guests enrol nothing. Expected from the 14/12 measurements (unverified until
the probe runs): avell (OpenSSH 10.6) negotiates `mlkem768x25519-sha256` with `pq` auth; openclaw (9.6p1) has
`sntrup761x25519-sha512@openssh.com` and no PQ signatures, so `classical (target sshd lacks PQ signatures)`;
nextcloud (Ubuntu 20.04, likely OpenSSH 8.2, which predates sntrup761) will probably need
`--allow-classical-kex`.

### Post-quantum inventory: what is still classical

Operator 14/12, "post-quantum where we can". Done: `wa ssh` KEX is pinned to PQ hybrids, fleet recovery keys
are `ssh-mldsa44-ed25519` where sshd allows, and the fleet-sync bundle is hybrid X25519 + ML-KEM-768 (v2).
Symmetric parts (XChaCha20-Poly1305, SHA-256, Argon2id; the keystore's `root-key.wrap`) are already fine at
256-bit keys. Still classical-only, listed not implemented:

| Where | Classical today | PQ step | Cost |
| --- | --- | --- | --- |
| Mesh identity / roster (`wa-mesh/src/identity.rs`, `wa-mesh-core`, rendezvous binds by key) | ed25519 `node.key` signs hello, roster, fleet key | hybrid ed25519 + ML-DSA-65 signatures, both required to verify | large: new key per node, roster/hello format version, every peer upgraded together; ML-DSA crate not in lockfile; 3.3 KB sigs |
| Fleet-sync signatures (`fleet_sync.rs` bundle + pq-key) | ed25519 | follows the mesh identity (same key) | small once the mesh has an ML-DSA key; alone it would be a second identity (law 17) |
| Fleet-sync key distribution | ML-KEM key pinned by file, not in the roster | carry `mlkem768` in the signed roster entry | medium: wa-mesh roster schema + 1184 B per node |
| Release signing (`wa-host/src/release.rs`, `scripts/sign-release.sh`, `fleet-sign.sh`) | ed25519 `release-signing` / `fleet-release` in the vault | dual signature: keep ed25519, add ML-DSA-65 (or SLH-DSA) line, verifier requires both once trust lists carry both | medium: new vault key kind, trust-file `alg` line, every installer verifies both |
| Relay transport (`wa-host/src/mesh_transport.rs`, ureq + rustls 0.23 ring provider) | TLS 1.3 ECDHE (X25519/P-256); the ring provider has no X25519MLKEM768 | switch rustls to the aws-lc-rs provider (has X25519MLKEM768) or wait for a pure-Rust PQ group | medium: aws-lc-rs is a C/cmake build on every target incl. Android/Windows; the relay must offer the group too |
| Vault recovery wrap (`wa-keystore`, `root-key.wrap`) | symmetric only (keyring/DPAPI/Argon2id + XChaCha20) - no public-key step | none needed; a future escrow-to-another-node wrap must use this ML-KEM hybrid | none now |

### What integration needs (the WASI 0.3 / wasmtime 50 upgrade)

* `wa:kernel/keystore` is tier B with `"keystore": true` in the manifest and is **not linkable yet**
  (`served: no` in the table): the host function lands with the 0.3 component runner, together with the
  vault component's own world (`world vault-component`, which needs `wit/vault/vault.wit` reachable from
  `wit/kernel-v2` - a copy in `deps/` or a deps directory, and a doc-table row of its own).
* The engine must be `wasm32-wasip2`-clean before a component body can run it. `ring` is not, so `sign`
  needs `ed25519-dalek` (pure Rust) inside the guest, or - better - `sign` moves behind
  `wa:kernel/keystore` so the seed never enters a component at all. `rust/wa-vault` is host-side today on
  purpose; `REPORT.md` records this as the open decision.
* `wa vault` is dispatched by `rust/wa-capabilities::vault_cli::run_node` from `rust/wa-host/src/main.rs`
  (landed 09/11, with `rust/wa-host/tests/vault_cli.rs` proving the round trip, the fleet signature and
  the keystore refusal through the real binary).
* **No node installs `components/vault.wasm` yet, and the deploy does not look for one.** Every vault
  operation a node answers today runs the host-side engine in `rust/wa-vault` (the CLI above, and
  `wa_kernel_runtime::vault_host` for a run's credentials-by-reference). An installable component needs
  three things this stream could not honestly produce: a guest-clean `wa-vault` (the `ring` split above,
  plus `wa-keystore`/`wa-vault` being buildable for `wasm32-wasip2` - `wa-keystore` is outside the edit
  set of this work), the linkable keystore host function, and a pin in `components.lock` made from real
  bytes on the machine that builds components. Adding the name to `components.lock` without bytes, or to
  the deploy's required list, would fail every deploy that cannot reach the new release bundle (the
  bundle's tag is the lock's sha), so deploy was left alone: the recipe is in `REPORT.md`.
* `wa fleet revoke|rotate|anchor` do **not** push: `wa fleet push-roster` stays the per-node act
  (`docs/MESH.md` §7), so a change is reviewable before it reaches a node.

## Connector credentials: what an approval covers, and what it does not

A stdio MCP connector may name vault entries (`vault_env`) instead of a key file; the kernel opens this
node's vault and puts each value in the child's environment at launch, by reference
(`rust/wa-capabilities/src/operations.rs`, `docs/MCP.md`). The entry NAME travels through Lua, the
definition and the request file; the value never does.

**The approval is a digest, not a flag (18/11; form v3, 20/11).** Only the operator - or a master's own
top-level session (`lua/core/authority.lua`) - may start such a connector (`/mcp <id> probe`, then
`/mcp <id> on` at their own terminal), and that act records a SHA-256
over what the launch IS: the program, the directory it runs in, the plain (non-vault) environment it asks
for, its arguments in order, **every file the launch can run or load**, and the vault names it asks for.

"Every file the launch can run or load" is the CLOSURE of the code, decided by what a launch RUNS rather
than by a name's extension (v1 was a list of names carrying a script extension, and it was not true: a
relative `conn.mjs`, an extensionless program and every imported module were never hashed):

* the program, unless it is the PLATFORM's - a path under `/usr/bin`, `/bin`, `/usr/lib`,
  `/usr/lib64`, `/usr/libexec`, `/usr/sbin`, `/nix/store`, `/snap`, `/System`, `/opt/homebrew`,
  `/usr/local/bin`... that is root-owned and not group/other-writable, with every directory above it the
  same (`host.path_facts`; on Windows the prefix list alone decides, because there is no uid to read).
  `/usr/local/bin` and `/opt/homebrew` belong to the USER on macOS, so an interpreter installed there is
  not the platform's and is hashed. A program anywhere else - `~/bin/conn`, `<install>/bin/mail-mcp`,
  with an extension or without, a script or a compiled binary - is the connector's own code;
* **the interpreter the launch actually spawns** (`M.node_program()`: `WA_NODE`, then the copy the
  installer provisions, then `node` on `PATH`), resolved through the PROCESS `PATH` - the one a spawned child
  inherits, `host.executable_on_path`, which is the same function the kernel resolves a bare program name
  with - and through its realpath. Not `host.getenv("PATH")`, which answers the host's config first and named
  one node while the child ran another. That
  process is the one the vault values are put in, and v2 covered the DEFINITION's program instead, so
  `WA_NODE=/tmp/x` or a rewritten `<data>/node/bin/node` was code no approval named. It is hashed unless it
  is the platform's own, and its bytes are hashed in chunks (`host.file_sha256`): a node binary is a
  hundred megabytes and never passes through Lua. `<data>/node` is a `secret_guard` root as well, so an
  agent tool can neither read it nor replace it;
* every ARGUMENT, resolved the way node resolves it - from the connector's own directory when the
  definition names one, and in node's own order: the exact name, then `.js`, `.json`, `.node`, then the
  directory it may name (`package.json`'s `main`, then `index.js`/`index.json`/`index.node`) - and every
  file that exists is hashed. `.mjs` and `.cjs` are NOT implied (measured on node 26: `node ./a` with
  only `a.mjs` beside it fails with "Cannot find module"), so a digest that named `a.mjs` for the word
  `a` named a file nothing runs - while `node ./a` with `a.js` beside it ran a file that list had not
  hashed. `program /usr/bin/node, args ["server"], cwd /home/u/conn` runs `/home/u/conn/server.js`, which
  v2 never saw because `server` has no slash and no extension - and when MORE than one file answers to
  that word, the connector is REFUSED (`vault_approval_argument_ambiguous:<value>`), because which one
  runs would be node's priority rather than the operator's approval. The value of an option
  (`--mode stdio`) is a value, not a file; an option that names a file (`--require`, `-r`, `--import`,
  `--loader`, `--env-file`, `--config`) has its value resolved and hashed;
* what those files run in turn: an `import`/`require` of a local path, a `new Worker('literal')`, a
  shell `source`/`.` of a path, and a wrapper that RUNS another script (`exec ./inner.sh`,
  `bash ./inner.sh`);
* the node's MCP runtime (`M.RUNTIME` in `lua/core/mcp.lua`), which is what actually speaks MCP for a
  custom connector.

### The allow-list: what a vault connector may RUN (round 8)

Rounds 6-7 refused interpreters by NAME, and every review found another name or another wrapper: `python3`,
`python3.11`, `pypy`, a copy of python called `py`, `env node conn.mjs`, `timeout 30 node conn.mjs`, a
`#!/bin/sh` file called `node`. A name is not a program. So the rule is an ALLOW-LIST, and the question it
answers is "what IS this file", not "what is it called":

| the program's REALPATH is | the answer |
| --- | --- |
| `node`, `nodejs`, `sh`, `bash` or `dash` (the basename of the realpath, symlinks resolved), and the file's leading bytes are ELF, Mach-O or PE | **allowed** - the two families this digest can follow (JavaScript through its imports, POSIX shell through `source`/`.`/`exec` of paths) |
| a native binary the operator explicitly vouched for with `/mcp <id> on --native <absolute path>` | **allowed** - recorded in the approval with its sha256; its own loads are outside the digest (below) |
| anything else | **refused**, whatever its name - the KERNEL's string is `vault_approval_program_not_allowed:<program>` (round 9: `vault_approval_interpreter_unfollowed` no longer exists; the console's own refusal is prose in its `problems` list, which `docs/MCP.md` quotes) |

That last row is the whole point, so it is worth saying plainly: **every other program is refused**.
`python`, `perl`, `ruby`, `R`/`Rscript`, `php`, `java`, any interpreter, a **copy** of one under another
name, and a file under an allowed name that is not a native executable (a shebang, plain text, a small
script - `vault_approval_program_not_native:<program>`) - an interpreter in disguise. Symlinks are resolved
first (`host.path_facts`), so a link does not hide the file it points at, and the kernel asks the same
question from the bytes on disk.

**Wrappers** are refused as the program, by realpath basename as well: `env`, `nice`, `ionice`, `timeout`,
`setsid`, `stdbuf`, `xargs`, `sudo`, `doas`, `nohup`, `chrt`, `taskset`, `unshare`, `firejail`, `bwrap`,
`flock`, `time`. Each RUNS the program after it, so the file the approval names would not be the file that
runs; `sh -c 'env ...'` is already refused as inline code. An **argument that resolves to an interpreter or
a wrapper** (realpath) is refused too: `node ./bin/python3 script.py` runs python from a file the digest
would otherwise name.

One table is the source of both implementations - `fixtures/mcp-refused-names.json` (the allow-list, the
interpreter names and the wrapper names) - and both sides compare a name case-insensitively, as Lua did and
Rust did not: `Rscript` is refused as `rscript`. Each side's test asserts its own lists against that file.

Inline code is compared **before the `=`** and **inside a short cluster**: `--eval=...`, `--print=...`,
`-pe` (which is `-p` and `-e`) and `-ec` (which is `-e` and `-c`) are all refused by their own flag. A long
option is never split, because `--print` is one flag and not `--p`, `--r`, `--i`, `--n`, `--t`.

**`--native` is the operator's own voucher, and it is the one exception.** At the operator's terminal:

```
/mcp <id> probe
/mcp <id> on --native /absolute/path/to/binary
```

It records a line `native <realpath> <sha256>` in the approval, so the voucher covers THOSE bytes: replacing
the binary voids the approval (`vault_approval_native_changed:<path>`), and so does a launch that does not
carry it (`vault_approval_native_unreadable`, `vault_approval_native_not_covered`). **The digest cannot see
what a native binary loads.** Its own imports, `dlopen`s and child processes happen inside a program whose
bytes are hashed once - a compiled connector is trusted as a whole, by the operator who named it, and not
one file at a time the way a script is. Vouch for a binary you would run yourself, and only that one.

A connector whose code cannot be closed is REFUSED rather than approved with a digest that only looks
complete (`mcp_vault_code_not_covered`, whose `problems` list names each reason):

* an argument that may name a file and cannot be resolved (`server` with no cwd to resolve it from, or a
  name that is not there): a file that does not exist when the operator approves can exist when the
  connector launches;
* inline code (`node -e`, `sh -c`, `eval`, `new Function`, `require('vm')` and `runInThisContext`), a
  shell command substitution, and an `exec` of a value: no digest of files can name a string that is
  evaluated. The `vm` module is caught when it is imported or required under ANY name and used through
  `.Script`, `.compileFunction` or `.runIn*`, not only when the literal `vm.Script` is spelled: binding it
  to a name first was the round-7 gap;
* a script that starts a process itself (`child_process`) or loads an addon by handle
  (`process.dlopen`). The node's OWN MCP runtime is exempt from this one rule and from no other: it is the
  harness that spawns the connector, its bytes are in the digest, and the request seal below is what checks
  the program it spawns;
* a relative path (`conn.mjs`, `./conn.mjs`) that is not resolved above: node resolves it from the
  connector's own directory, which the digest names but does not contain;
* a program that is a bare name (`node`): it is resolved through PATH, and a name is not a file;
* a package runner (`npx`, `uvx`, `bunx`, `pnpm`, `yarn`, `pipx`, `corepack`): its code comes from a
  cache or a registry;
* an import of a bare package (`import x from 'left-pad'`, i.e. `node_modules`) or an import whose name is
  computed (`import(name)`): the digest can name neither;
* a PROGRAM that is not on the allow-list above: every program outside it is refused, whatever its
  name, rather than named in a list of interpreters that a wrapper or a copy always got around;
* an option that makes an interpreter run code this digest cannot name - `-c`, `-e`, `-E`, `-m`, `-p`,
  `-r`, `--eval`, `--print`, `--command`, `-command`, `-encodedcommand`, `--module`, `--require` - when the
  program is one this digest cannot classify (`vault_approval_inline_code:<flag>`). The flag is compared
  before its `=`, and a short cluster is split, so `--eval=code`, `--print=1`, `-pe` and `-ec` are each
  refused by their own flag; a long option is never split. For the two families it does follow its own list
  decides: `node -r file` names a FILE and is hashed, `sh -c` is inline code;

So a connector that names a vault entry names an ABSOLUTE program, absolute paths, or paths its own named
cwd resolves - and the interpreter the node spawns is either the platform's own or a file this digest
names. On a node whose `node` is only on `PATH`, the interpreter is resolved ONCE, at approval time,
through the PROCESS `PATH` a spawned child inherits (`host.executable_on_path`, the function the kernel
resolves a bare program name with) - and a host that cannot answer that question refuses the approval
rather than naming a guess. The `host.getenv("PATH")` form is not used: it answers the config first.

Three places check it, and any one of them refuses:

* `lua/core/mcp.lua` recomputes it before a call, a probe or an enable - `mcp_vault_approval_stale` when a
  script, an argument, the cwd, the environment or the interpreter changed after the operator approved it;
  `mcp_vault_approval_missing` for a row approved before this form (an older digest is refused by name
  rather than compared against a text it could never match); `mcp_vault_code_not_covered` for the forms
  above;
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
  `vault_approval_program_native_not_executable:<program>`,
  `vault_approval_argument_not_allowed:<value>`, `vault_approval_native_unreadable:<path>`,
  `vault_approval_native_changed:<path>`, `vault_approval_native_not_covered:<path>`,
  `vault_approval_interpreter_not_covered:<path>` or `vault_approval_mismatch`, and after the spawn it
  hashes those same files again (`vault_approval_changed_since_check:<path>`, which kills the operation - the
  value had already been put in the child's environment at launch, so the refusal says to treat it as
  exposed and to rotate it);
* the request file the child is about to read is checked against the same approval and sealed -
  `vault_request_program_mismatch`, `vault_request_arguments_mismatch`,
  `vault_request_cwd_mismatch`, `vault_request_environment_mismatch`,
  `vault_request_file_not_covered:<path>`, `vault_request_program_not_covered:<path>`,
  `vault_request_path_not_absolute:<path>`, `vault_request_transport_not_checked`,
  `vault_request_unreadable`, `vault_request_unnamed` (below, and `docs/MCP.md`).

Nothing is launched and no value is read when any of them refuses.

So editing a connector's script, an argument, its cwd, the environment it asks for or the interpreter the
node spawns after the approval voids the approval, and so does a deploy that replaces the MCP runtime or an
upgrade of the interpreter: a vault connector asks for the operator's probe/on again after an upgrade.

**What the digest does not promise (20/11).** It is a statement about FILES at two moments - before the
spawn and again just after it - not a sandbox. The hash and the child's `open(2)` are not one atomic step:
a rewrite that lands between them is caught only if it happens before the second hash, and the operation is
then killed with whatever it already did. The window is milliseconds and it is not zero. A platform-owned
interpreter is trusted by OWNERSHIP (root-owned, not group/other-writable), never hashed, so a package
manager that replaces it sits outside the digest. On Windows there is no uid to read, so the prefix list
alone decides what is the platform's. A binary is hashed and never parsed: what a compiled program does at
run time is not priced here - and a native binary the operator vouched for with `--native` is outside it
for the same reason, which is why the voucher is the operator's own act and names the sha256 it vouches
for. And the approval can still be forged by a hand that can write `memory.db` -
the residual hole the last section states.

**The request the child reads is sealed (19/11).** `lua/core/mcp.lua` writes the whole launch to
`<data>/mcp/requests/<uuid>.json` - the file `scripts/mcp-client.mjs` spawns `server.program`,
`server.args` and `server.cwd` from - and `lua/core/mcp_session.lua` writes the equivalent seed for a read
session. The approval above describes the CONNECTOR's command, and until this was closed nothing compared
the two, while the directory was writable by the agent (it is in `secret_guard.ROOTS` now): a background
loop could rewrite `server.program` between the console's write and the child's read and choose the program
that got the value. Two halves close it:

* the kernel reads that file, refuses unless its `server` is the program, the arguments and the cwd the
  operator approved, and gives the child the sha256 of the exact bytes it read
  (`WA_MCP_REQUEST_FILE`, `WA_MCP_REQUEST_SHA256`) - `seal_request` in
  `rust/wa-capabilities/src/operations.rs`;
* the child reads the file ONCE and hashes those same bytes before spawning or connecting
  (`mcp_request_changed_since_approval`, `mcp_request_path_mismatch`, `mcp_request_not_approved`), so a
  rewrite after the kernel's check reaches nothing.

**The residual hole, stated rather than hidden.** The agent and the node run as the same uid. The agent's
own tools refuse `memory.db` (and its `-wal`/`-shm`) and the connector script directories
(`lua/core/secret_guard.lua`: `read`/`write`/`edit`/`ls`/`grep` and a `bash` that names them), but that
guard is a path rule: a deliberately obfuscated shell command can still write either. So an approval ROW
can still be forged by hand - a `vault_approved: true` and a digest computed over whatever the forger
intends to run - and the digest check cannot tell a forged approval from a real one, because both are
just rows in a store the agent can reach.

The complete fix is an approval the registry cannot mint: the operator SIGNS the definition (its digest)
with a key that lives in the separate-uid vault, and the launch verifies that signature against a public
key it reads from the environment or from the operator's own file, never from the store under check. That
is a follow-up design, not something this change claims to have done.
