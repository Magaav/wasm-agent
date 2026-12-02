# An Anthropic API key is a provider of wa

Branch `change/anthropic-api-key-is-a-provider`, base `origin/main` (47d32663c). Written 02/12/2026, all prices and
model facts read from Anthropic's own pages on that date (URLs below, and in the data file).

## What was added

A fourth provider route, `anthropic-api` (label **Anthropic (API key)**), that spends a balance instead of a
Claude subscription's quota. It speaks the same Messages protocol as the subscription and shares **none** of its
request shape.

| file | what it does |
| --- | --- |
| `lua/core/provider.lua` | the `anthropic-api` profile; **one** function that decides a request's headers (`M.request_headers`); the credential as a header (`M.credential_value`, trimmed, refused by name when malformed); the two named refusals (`M.anthropic_api_refusal`); the spend gate and the spend record inside `complete_with`; the api-key thinking contract in `M.capabilities` |
| `lua/core/adapters/anthropic_messages.lua` | `M.api_key_headers` (the version, and every subscription header removed) and the api-key thinking shape (`thinking: {type:"adaptive"}` + one top-level `output_config.effort`, no `display`, no markers) |
| `lua/core/spend.lua` (new) | the price reader, the per-request tier arithmetic, the day book (per day, per model, per session), the dollars ceiling and its named refusal, and the rows `/stats` prints |
| `config/model-prices.json` (new) | **the owner of the prices**: `fetched_at: 2026-12-02`, one `source` URL per number, Claude Haiku 5.5's two prompt-length tiers, and cache read / 5-minute write / 1-hour write per model |
| `vault/wa_vault.py` | the live route: `/anthropic-api/v1/*` → `https://api.anthropic.com/v1/*`; `anthropic-api.key` in the vault's data; `/login/anthropic-api`; the admin API's save/remove/test; the forward request sets `x-api-key` + `anthropic-version` and **refuses** an inbound `anthropic-beta` by name (`vault_subscription_header`) |
| `vault/page/{index.html,app.js}` | the operator's row for the route: paste, save, remove, enable toggle |
| `lua/core/vault.lua` | `ROUTES["anthropic-api"] = /anthropic-api` (shipped to `127.0.0.1:8810`) |
| `lua/core/provider_management.lua` | `/login` lists **Anthropic (API key)** beside the subscription; its key page pastes into wa-vault; a vault-less node reads `ANTHROPIC_API_KEY` (not another provider's variable) |
| `lua/core/model_profile.lua` | the built-in transport for the route (`tool_call`, the protocol it shares with the subscription) — without it a run refuses with `provider_cannot_call_tools` |
| `lua/core/model_window.lua` | the four current Claude models' documented windows (1M) and output caps (128K) |
| `lua/core/chat.lua` | `/stats` prints the route's spend (dollars, four token counts, prompt total, per model, this session, the ceiling) |
| `scripts/test-anthropic-api-key.lua` (new) | the offline row: profile, **exact** header sets on both routes, the key trimming and the malformed-key refusal, the two refusals, the price file's shape, three hand-computed prices incl. the tier boundary and cached tokens, the day book, the ceiling |
| `scripts/test-anthropic-api-key.py` (new) | the end-to-end row: the real `vault/wa_vault.py` in-process with its Anthropic base at a stub, the key route, the forward headers, a real `wa` turn, the refusals (one request each), the spend read back, the ceiling |
| `scripts/lib/anthropic-api-key-{login,spend}.lua` (new) | the two halves the python row drives inside `wa`: `/login` + `/model`, and the day book read back from the db the turn wrote |
| `scripts/fast.sh`, `scripts/lib/fast-rows.sh` | the rows are wired in (check `anthropic-api-key`, plus a row-map entry for the price file and the vault) |

The subscription route is **not edited**: its profile, its headers, its system prefix and its adapter branches are
byte-identical, and its own end-to-end row still passes (below).

## Step 0, re-read on this node (file:line)

**(a) What a model request takes today.** `lua/core/provider.lua:1901` builds the URL from `base_url`; a vaulted
route's base comes from `lua/core/vault.lua:40-43`, so `provider.lua:87`/`:125` + `vault.lua:20,:23` give
`http://127.0.0.1:8810/<route>`. `headers_for` (`provider.lua:690-700`) sends the placeholder
`wa-vault-brokered` (`vault.lua:15`). `vault/wa_vault.py` `ProxyHandler.proxy` (:997) then: `route()` (:887-899)
maps the path to a fixed upstream, `DROP_REQUEST` (:99-107) drops the node's `authorization`/`cookie`/`x-api-key`,
:1014-1024 sets the real `Authorization: Bearer` from the vault's key or account, and the body streams back
chunked. **node → python wa-vault on 127.0.0.1:8810 → upstream**, and the key never enters the Lua process.

**(b) wa_vault.py in the tree, and how it ships.** Source: `vault/wa_vault.py` (67,225 B, sha256 `76accde5…`).
The installed copy is content-addressed at `~/.local/lib/wa-vault/<hash>/wa_vault.py`, run by the user unit
`wa-vault.service`, whose drop-in `version.conf` sets `ExecStart=…/d6953aef/wa_vault.py` (byte-identical to the
tree file today), `WA_VAULT_DATA=~/.wasm-agent/secrets/wa-vault/data`, `WA_VAULT_BIND=127.0.0.1`. No file in this
tree installs that path — the installation is the coordinator's (docs/VAULT.md:182). **Live `/status` today**:
`opencode-go` (key, enabled) and `anthropic` (OAuth, `account-1`, signed in); there was no third route before this
change.

**(c) The Rust pieces.** `WA_MODEL_GATEWAY` is unset and no `wa-capabilities` crate wires `host.model_gateway`
(only `rust/components/model-gateway` and `wa-model-router` mention it), so the node's model calls do **not** pass
through the gateway component. `rust/wa-vault` + the `wa vault` CLI is real but dead on this node: `wa vault status`
answers `vault: sealed_blob_refused` (the root-key wrap cannot be opened, `rust/wa-keystore/src/seal.rs:52`); its
other use is release signing.

### The entry name and the command (amendment 19:06:13Z, superseded by 19:08:55Z)

- The vault entry this route reads is the vault service's key file **`anthropic-api.key`** (provider route id),
  not a named entry `ANTHROPIC_API_KEY`. On a node **without** a vault the provider reads the environment variable
  **`ANTHROPIC_API_KEY`** instead (`provider.lua`, the profile's `api_key` line).
- `wa vault set ANTHROPIC_API_KEY --from <path>` is a **real** command (`rust/wa-vault/src/cli.rs`, `set`, and
  `read_value` at :245) but it writes the node's own Rust vault (`WASM_AGENT_VAULT_DIR`, `~/.wasm-agent/vault`),
  which (i) is dead on this node (`sealed_blob_refused`) and (ii) is not read by the provider path at all — no host
  capability hands a vault value to the Lua process; only components get one, through
  `wa:kernel/credentials.get`. So the refusal names the door that actually feeds this route: **`/login` in
  `wa chat` → “Anthropic (API key)”**, or the vault page's row at `127.0.0.1:8801`.

### The trailing newline (amendment 19:06:31Z)

- `rust/wa-vault/src/cli.rs` `read_value` strips **exactly one** trailing `\n` and nothing else: a `\r\n` file leaves
  the `\r` in the value, and a trailing space or a second newline stays.
- The live vault trims both ends twice: `write_key` stores `value.strip()` and `read_key` returns
  `handle.read().strip()` (`vault/wa_vault.py`), and this change names that function `trim_key` so the door's own
  test (`/login` with `"  <key>\r\n"`) proves it.
- `wa` itself now trims ASCII whitespace at both ends of the credential at the one place it becomes a header
  (`provider.M.credential_value`), and **refuses by name** when whitespace is left INSIDE:
  `anthropic_api_key_malformed: … nothing was sent`. The row's fixture key ends in `\n` and is asserted trimmed.

## Rows and what they measured here (omarchy, 02/12)

| row | result |
| --- | --- |
| `scripts/test-anthropic-api-key.lua` | **81 checks, 0 failed** |
| `scripts/test-anthropic-api-key.py` (`WA_BIN`) | **49 checks, 0 failed** |
| `scripts/test-anthropic-subscription.py` (the route I must not touch) | **56 checks + its /login row 32 checks, 0 failed** |
| `scripts/test-vault.py` (the whole vault contract) | **116 checks, 0 failed, 0 skipped** |
| `scripts/test-vault-routing.lua` | 4 checks, 0 failed |
| `scripts/test-subscription-limits.lua` | 11 checks, 0 failed |
| `scripts/test-refusal-contract.lua` | 18,586 checks passed (inventory regenerated: 640 codes) |

What the new rows pin, in the order the brief asks for them:

- **request shape (headers exactly).** An api-key request carries `Content-Type`, `Accept`, `User-Agent` (the
  route's own), `x-api-key` and `anthropic-version: 2023-06-01` — that set, no more (offline row). End to end, the
  upstream sees the real key in `x-api-key`, the version, **no** `Authorization`, **no** `anthropic-beta`, **no**
  `x-app`, **no** `anthropic-dangerous-direct-browser-access`, and no `claude-cli/` user agent.
- **the red row the brief asks for.** The api-key header set is compared name-by-name with the subscription's
  (`M.subscription_header_names`, read from the adapter): the intersection is empty. `Accept`/`User-Agent` are
  excluded from that list on purpose — every request carries them, and what identifies the subscription there is
  the *value* (`claude-cli/…`), which is asserted separately.
- **stream + tool use through the fixtures.** Round 1 streams a `tool_use` call for `run` with `input_json_delta`
  fragments; round 2 sends its `tool_result` back, and the body's system blocks are byte-identical between rounds.
- **prompt caching.** The adapter's breakpoints are on `system[0]`, the last tool and the last user block on both
  rounds, and the second reply's `cache_read_input_tokens` (777) and `cache_creation_input_tokens` (55) are read
  into wa's usage numbers — asserted in the day book, not in the log.
- **the refusals.** 401 → `anthropic_api_key_refused` naming `/login`; 402 (and a 400 that names the credit
  balance, and a spend-cap 429) → `anthropic_api_balance_exhausted`; both in **one** request, because both names
  are in `M.is_final`'s list. A missing vault key → `401 vault_credential_absent` **with nothing sent upstream**.
- **the ceiling.** At the day's ceiling a *new* turn is refused with `anthropic_api_daily_ceiling: … has spent $X
  of its $Y daily ceiling … raise it with WASM_AGENT_SPEND_DAILY_USD=<dollars> (or off)` and **no request is
  sent**; a turn already running finishes (`round > 1` is never refused; nor is a compaction inside a turn).
- **the money.** Claude Haiku 5.5's two tiers are chosen per **request** from the prompt tokens it carried
  (uncached input + cache reads + cache writes, per Anthropic's own definition), cache reads and 5-minute writes
  priced at their own rates: 50k in + 1k out = $0.0055; a 60k prompt with 40k cached read and 10k written =
  $0.00315; exactly 100,000 tokens is still tier 1, one token over is tier 2 at 5x the input rate.

## Not verified here (and why)

1. **`wa conform claude-haiku-5-5` has NOT been run for real.** It needs the key in the vault, which only Victor
   places; no key was read, printed or copied. Until it is run, the route's transport comes from
   `lua/core/model_profile.lua`'s table (measured from the protocol it shares with the subscription), which is the
   documented default for a provider nobody has measured yet. **The command:** with the key in the vault, from
   the tree, `WASM_AGENT_PROVIDER=anthropic-api wa conform claude-haiku-5-5` — it measures in a scratch home and
   prints the profile to install. If it fails an item, that item is the reason to move the default model, not a
   silent switch.
2. **The live vault service still runs the installed copy** (`~/.local/lib/wa-vault/d6953aef/wa_vault.py`). This
   branch changes `vault/wa_vault.py` in the tree; the running service picks it up at the next deploy/install,
   which is outside this tree (docs/VAULT.md:182). Until then the route answers `404 vault_no_route` on this node.
3. **A real paid request was never made**: every upstream is a local stub (`127.0.0.1`), so no dollar of the $100
   was spent and no real 401/402 was seen — the refusal shapes come from Anthropic's error documentation
   (`platform.claude.com/docs/en/api/errors`, read 02/12) and are exercised against those shapes.
4. **The dollars-per-worker-hour question is not answered** — it needs one worker on a real mission, which the
   brief puts after this branch.

## Named limits of the change

- With `WA_MODEL_GATEWAY=1` the call is made by the component and neither the gate nor the ledger in
  `complete_with` runs (the flag is unset on this node and the component is not wired in this host). The paid route
  is therefore gated and priced on the **native** path, which is the path this node uses.
- The two new refusals are built from the provider id at run time (`<id>_key_refused`, `<id>_balance_exhausted`),
  so they do not appear in the generated static inventory `lua/core/refusal_codes.lua` (it collects literal
  `code:` shapes). They are still named, single-line, actionable and final for the loop.
- The 402 status is only treated as final for **this** route (`M.anthropic_api_refusal`); `M.is_final`'s shared
  status table is unchanged, so no other route's retry behaviour moved.
- The spend ledger is one JSON document in the node's state (`spend`), bounded to 60 days and 400 sessions. It is
  written once per reply; a write that fails is swallowed (a ledger may lose a row, a turn may not lose its
  answer).
- `WASM_AGENT_SPEND_DAILY_USD` defaults to **20** dollars a day for this route. `off`/`none`/`0` removes the
  ceiling on purpose; anything unreadable falls back to 20 rather than to unlimited.

## Amendments acted on

- **2026-12-02T18:57:16Z** — `claude-haiku-5-5` as the default (it is the profile's `default_model`), the two
  prompt-length tiers priced per request, cache reads and writes at their own prices, one **dated** data file
  owning the prices (`config/model-prices.json`, `fetched_at` + a `source` URL per number), conform's profile not
  silently replaced. **Acted on.**
- **2026-12-02T19:06:13Z** — confirm the entry name and name the fixing command. **Acted on in part and
  superseded**: the missing-entry row exists (refusal, names the door, no network call), but the name is
  `anthropic-api.key` in the live vault (`ANTHROPIC_API_KEY` is the environment fallback) and the named command is
  `/login`, not `wa vault set` — reasons and file:line under *Step 0* above.
- **2026-12-02T19:06:31Z** — the trailing-newline question, answered from the code (`read_value` strips exactly one
  `\n`; the live vault strips both ends), with the provider trimming and refusing inner whitespace by name, and a
  fixture key ending in a newline. **Acted on.**
- **2026-12-02T19:08:55Z** — stop writing against the gateway layer; redo Step 0; follow the live python vault
  exactly like the opencode-go key route (key file, `/login` door + page row, forward route that injects
  `x-api-key` + `anthropic-version` and strips inbound auth, the Lua route, the provider), and name `/login` in the
  refusal. **Acted on.** (Only the Rust vault's own `read_value` was read, to answer the newline question.)

Not acted on: none.

## Commits on this branch

| commit | what |
| --- | --- |
| `f6dd627e0` | the route: provider profile, one header decision, the refusals, the spend ledger and its data file, the live vault's route/door/page row, `/login` and `/model`, the transport and window tables, `/stats`, both new rows, and their wiring into `scripts/fast.sh` |
| `9f8c9b588` | the row map: the two new `scripts/lib/anthropic-api-key-*.lua` helpers were unaccounted paths, so every proof of this branch ran the WHOLE suite. They are named by the `anthropic-api-key` check, which the map's naming rule does not count; the entry that already covers the price file and the vault now covers them (`scripts/required-rows.sh` went from `WHOLE SUITE (*)` to a narrowed plan). |

## Pre-existing failures

None encountered: every row run for this change is green here, including the two rows that judge the routes I did
not touch (`test-anthropic-subscription.py`, `test-vault.py`). No `git stash` was used at any point.

## The pre-check, and exactly where it stands

`~/Work/missions/precheck.sh` was started on `f6dd627e0` and **stopped by the orchestrator** (pgid 3781638,
19:36Z) for machine load while a landing re-proof was running. What that run did prove before it was stopped: it
built THIS tree's node binary (`.wa-scratch/wa-fast-ZWbpCU/bin/wa`, sha256 `32db5c2c…`, 86,822,536 bytes) and both
new rows pass on that binary — `scripts/test-anthropic-api-key.lua` **81 checks, 0 failed** and
`scripts/test-anthropic-api-key.py` **49 checks, 0 failed**. It had selected the whole suite only because of the two
unaccounted paths `9f8c9b588` fixes.

The pre-check is **gated on a machine condition, not on this change**: per the planner's 19:35Z amendment it may
run only when no landing is in progress (`pgrep -f "landing-queue.mjs land"`), and
`change/landing-merge-is-a-recorded-fact` was landing when this turn ended. The command, to run when the machine
is free:

```
bash /home/victor/Work/missions/precheck.sh /home/victor/Work/missions/anthropic-api-key-is-a-provider/wt change/anthropic-api-key-is-a-provider
```

It now plans a narrowed run; exit 4 is a parse failure, 1 a row this branch adds, 3 the machine could not run it.
