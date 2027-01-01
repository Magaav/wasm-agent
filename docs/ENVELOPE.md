# Model-request envelope and tool surface

[ARCHITECTURE.md §6](../ARCHITECTURE.md#6-naming-and-execution-ownership) owns the
vocabulary: a run contains decision steps; each provider attempt is a model call
with its own **model-request envelope**. A step normally makes one call, but a
timeout retry can replay the envelope and overflow recovery can prepare a different
one in the same step. A preflight failure can make none. A turn is a speaker's
contribution, not a provider request. The prepared request includes the model, messages (instructions,
summary if any, and transcript), advertised tools when present, and applicable
output, reasoning, cache and streaming options. Summaries can use a different
model and no tools. `lua/core/agent.lua` builds context and the tool list;
`lua/core/provider.lua` assembles the request. The subscription bridge translates
that prepared input to its own provider wire request. Neither the selected settings
nor a predicted next context is the exact request of a past model call.

The shared work instructions explain `[...masked]`: a value is present but hidden.
Use an authorized reference, not the marker. The marker grants no access and does
not identify a credential. Ask for a reference rather than plaintext.

The **tool surface** (`tools[]`) is built in `lua/core/tools.lua` from the role
and, for a subagent, its approved profile. Dispatch independently enforces the
capability policy: advertising a schema does not itself grant execution. The
following is an orientation map, **not a frozen or exhaustive schema catalog**.
The current role-filtered list and schemas are shown under **engine → tools**
(`GET /tools`). That view also shows a **selected configuration/tool preview**
(`GET /model-configuration-preview`, with `/envelope` retained as a legacy alias): it
contains model, provider, base URL and advertised tools, **not** messages or
per-call options. It is not the full envelope and is not provider wire bytes.
For the available debug context/tool snapshot versus a reconstruction at report
time (neither a complete provider request), see
[OBSERVABILITY.md](OBSERVABILITY.md#live-efficiency-report).

## Declared and on-demand tools

<!-- generated:bootstrap-tools (scripts/sync-prompt-docs.lua) -->
New operator sessions declare 13 tools from the start (`lean`, the default): `bash`, `edit`, `read`, `recall`, `remember`, `session_worktree`, `skill`, `time`, `tool_call`, `tool_search`, `web_read`, `web_search`, `write`.
`codemode` is also declared when code mode is admitted for the run. Orchestration mode adds `subagent`.
`WASM_AGENT_BOOTSTRAP_MODE=classic` adds `capabilities`, `tool_result` (15 in all).
Every other permitted tool is called on demand with `tool_call`; the system prompt lists it with its cue.
<!-- /generated -->

Discovery takes two forms, and they are exclusive. `tool_search(query=...)` scores keywords;
`tool_search(names=[...])` loads an exact list of 1-8 tool names, and `query="select:a,b,c"` is the
same batch spelled inside one string. A batch is one loadout write (a single compare-and-swap on the
session's loadout row), so it is all loaded or `envelope_loadout_changed` with effect none. Every
permitted name is pinned and guided exactly like a keyword hit; a name that is unknown or not
permitted comes back in `missing` with the nearest permitted names, drawn from the caller's own
catalogue, so a denied name is never disclosed. Inside code mode `searchTools({names=[...]})` is the
same request: the guest's metadata over its own ceiling, which loads and admits nothing.
The declared tool list (and the system prompt that describes it) is **frozen per session**: it is
recorded on the session's first turn and every later request sends exactly those bytes, so a provider
prefix cache can hit. A later orchestration toggle, skill install, policy reload or instruction edit
arrives as an appended `[session update]` note instead of changing the prefix - including the
`subagent`/`route_task` definitions for a mode turned on mid-session, which are pinned into the
loadout like a `tool_search` hit. See [PROMPT-CACHE.md](PROMPT-CACHE.md).

<!-- generated:deferred-tools (scripts/sync-prompt-docs.lua) -->
Built-in tools not declared at bootstrap, as the progressive prompt lists them (the role, profile and mode still decide visibility):

- `memories`: List stored facts, with their ids
- `subscribe`: Wake once on an event, failure or deadline
- `wake`: Schedule your own next turn by time
- `wake_list`: List your pending self-wakes
- `wake_cancel`: Cancel a pending self-wake by id
- `notes_read`: Read the plan/notes document you own for this session
- `notes_write`: Replace your session notes (previous version archived)
- `notes_append`: Append to your session notes
- `notes_compact`: Keep the last lines of your notes and archive the rest
- `capabilities`: List the tools this account may use
- `lessons`: Recall or add what this fleet learned the hard way (symptom, cause, fix, rule)
- `fleetview`: One read-only view of the whole fleet: liveness, version, health, disk, components, work, incidents
- `spawn`: Start a child session on a bounded task, with the locks you choose
- `subagent`: Start and collect a child agent on a bounded task
- `sessions`: List your past sessions
- `session`: Read a session, paging earlier evidence
- `search_messages`: Search your own past sessions for text
- `resume_session`: Fold a past session into this one as context
- `tool_result`: Read an exact byte range of a truncated tool result
- `route_task`: Optional telemetry note: how this turn was handled (orchestration mode)
- `journal`: Read incident summaries (default) or explicit aggregate run-journal counts
- `forget`: Delete a stored fact by id
- `ls`: List a directory
- `grep`: Find lines matching literal text
- `diagnose`: Run a fixed read/grep check sequence once
- `surface`: Draw click-through desktop overlays: strokes, arrows, spotlight masks, cursor halo or live control hints
- `client`: Act on the user's machine: screen, mouse, keyboard, browser
- `shell`: Run a shell command on the client machine
- `spell_save`: Save a verified command sequence as a reusable spell
- `spell_compose`: Combine a verified spell sequence with its checks intact
- `spell_run`: Replay a saved spell
- `spell_list`: List saved spells
- `spell_get`: Read one saved spell in full
- `spell_forget`: Delete a saved spell
- `spell_export`: Export a spell for the sentinel to run
- `build`: What this node is running against the tree: binary path, sha256 and build commit, and the verdict between them (fresh, stale, edited, unknown)
- `nodes`: List this node and its peers
- `fetch`: Bring a file from another node here
- `put`: Send a file to another node
- `tui_refresh`: Reload this session's TUI after a deploy, once idle
- `session_debug`: Set a session's recording mode (debug or default)
- `session_fixture`: Export a session as a reproducible fixture
- `wave_autoflush`: Control coordinator acceptance and durable wave-end installation obligation
- `integrate`: Land an orchestration worker's tested tip; never deploy
- `resource`: Inspect resource ownership and reconcile interrupted effects
- `mcp_whatsapp_contacts`: Which WhatsApp chat a name means, with the candidates when a name is ambiguous
- `mcp_whatsapp_search`: Search or count WhatsApp messages by text, chat, sender, direction, media, kinds and dates
- `mcp_whatsapp_read`: Read one WhatsApp chat by JID or name, filter sent attachments, select fields or count by kind
- `mcp_whatsapp_reactions`: Who reacted to one WhatsApp message, with which emoji
- `mcp_whatsapp_media`: The media metadata of one WhatsApp message: mime, filename, size, sha256, duration
- `mcp_whatsapp_download`: Decrypt one WhatsApp message's media on the account node and return its file path there
- `mcp_whatsapp_backfill`: Ask the phone for older WhatsApp messages so search covers the account's past
- `mcp_whatsapp_send`: Send one WhatsApp message to an exact chat and answer WhatsApp's message id or its reason
- `email_send`: Send one email through the durable outbox, with the message id readable afterwards
- `email_send_status`: Read the state of a queued email send, with its message id when delivered
- `email_search`: Search every indexed email by text, sender, subject, mailbox or time window
- `email_read`: Read one mailbox newest first, or one message by uid, with its attachments listed
- `email_media`: The attachment metadata of one email, with the handle a download names
- `mcp`: List and manage MCP connectors; new or edited ones stay disabled until enabled
- `services`: List and manage long-lived WASI service components: start, stop, logs
- `capture_inspect`: Inspect retained model-request captures as bounded metadata before reading raw dumps
- `session_send`: Send a quiet message, wake an idle session or steer an active one
- `inbox`: Inspect your durable inbox without consuming messages
- `session_park`: Park a session: stop its run and hold its wakes
- `session_release`: Lift a session's park
- `session_handover`: Take over another session's notes, wakes and ops
- `node_update`: Ask another node to update itself, and read its outcome
<!-- /generated -->

## Tool catalogue

Generated from the schemas in `lua/core/tools.lua` (built-in tools only; a node's WASM plugins in
`~/.wasm-agent/plugins` and its MCP connectors are added at runtime). `client` is one tool whose
actions (screenshot, frame, move, click, type, key, shell, cdp) run on the client machine; `shell`
runs on the client too, while `bash` runs on this node.

<!-- generated:tool-catalogue (scripts/sync-prompt-docs.lua) -->
| Tool | Args (`?` optional) | Cue |
| --- | --- | --- |
| `time` | - | Ask this node's OS clock (local time with its offset) |
| `remember` | `content` `id?` `scope?` `tags?` | Store a fact the user asked you to keep |
| `recall` | `limit?` `query?` `scope?` | Look up stored facts before answering about the user |
| `memories` | `limit?` `scope?` | List stored facts, with their ids |
| `subscribe` | `event` `timeout_seconds` `delivery?` `failure_event?` `id?` `max_seconds?` `progress_event?` `prompt?` `reason?` | Wake once on an event, failure or deadline |
| `wake` | `reason` `at?` `done?` `every_seconds?` `in_seconds?` `key?` `probe?` `prompt?` | Schedule your own next turn by time |
| `wake_list` | `all?` | List your pending self-wakes |
| `wake_cancel` | `id` | Cancel a pending self-wake by id |
| `notes_read` | `version?` `versions?` | Read the plan/notes document you own for this session |
| `notes_write` | `text` | Replace your session notes (previous version archived) |
| `notes_append` | `text` | Append to your session notes |
| `notes_compact` | `keep_lines?` | Keep the last lines of your notes and archive the rest |
| `skill` | `limit?` `name?` `offset?` `query?` `snapshot?` | Discover procedures by query or load a full skill by name |
| `capabilities` | `names?` `status?` | List the tools this account may use |
| `lessons` | `action` `cause?` `fix?` `id?` `limit?` `query?` `rule?` `source?` `symptom?` `tags?` | Recall or add what this fleet learned the hard way (symptom, cause, fix, rule) |
| `fleetview` | `lessons?` | One read-only view of the whole fleet: liveness, version, health, disk, components, work, incidents |
| `tool_search` | `limit?` `names?` `query?` | Discover and load a permitted tool definition |
| `tool_call` | `arguments?` `calls?` `checked?` `cursor?` `name?` | Call a permitted tool by name without expanding permanent declarations |
| `spawn` | `prompt` `context?` `depth?` `idempotency_key?` `lifecycle?` `locks?` `model?` `profile?` `reasoning?` `report_on?` `scope?` `title?` | Start a child session on a bounded task, with the locks you choose |
| `subagent` | `action` `after_seq?` `base_commit?` `before_seq?` `byte_limit?` `byte_offset?` `context?` `continue_from?` `conversation_id?` `delivery_id?` `depth?` `id?` `idempotency_key?` `limit?` `locks?` `message_id?` `message_version?` `model?` `offset?` `parent_run_id?` `profile?` `prompt?` `query?` `reasoning?` `run_id?` `session_id?` `sibling?` `text?` `title?` `to_session_id?` `view?` `wait_ms?` `worktree?` | Start and collect a child agent on a bounded task |
| `sessions` | `all_owners?` `limit?` `node?` `path?` | List your past sessions |
| `session` | `session_id` `after?` `after_seq?` `around_seq?` `before?` `before_seq?` `byte_limit?` `byte_offset?` `limit?` `message_id?` `message_ids?` `message_version?` `node?` `view?` | Read a session, paging earlier evidence |
| `search_messages` | `after?` `before?` `byte_limit?` `group_by?` `limit?` `match?` `node?` `offset?` `query?` `roles?` `scope?` `session_id?` `sort?` `tool_name?` `view?` | Search your own past sessions for text |
| `resume_session` | `session_id` `limit?` | Fold a past session into this one as context |
| `tool_result` | `sha256` `limit?` `offset?` | Read an exact byte range of a truncated tool result |
| `route_task` | `route` `task` `reason?` | Optional telemetry note: how this turn was handled (orchestration mode) |
| `journal` | `view?` | Read incident summaries (default) or explicit aggregate run-journal counts |
| `forget` | `id` | Delete a stored fact by id |
| `bash` | `command` `cwd?` `stdin?` `timeout_seconds?` | Run a shell command on this machine |
| `read` | `path` `column?` `limit?` `node?` `offset?` `version?` | Read a file (text or image), paged |
| `write` | `content` `path` `node?` `truncate?` | Create or overwrite a file |
| `edit` | `path` `edits?` `node?` `range_edits?` | Replace a versioned range returned by read |
| `ls` | `node?` `path?` | List a directory |
| `grep` | `pattern` `context?` `extensions?` `ignore_case?` `limit?` `max_depth?` `node?` `path?` | Find lines matching literal text |
| `diagnose` | `steps` | Run a fixed read/grep check sequence once |
| `surface` | `action` `layers?` `monitor?` `ms?` `op?` `target?` `view?` | Draw click-through desktop overlays: strokes, arrows, spotlight masks, cursor halo or live control hints |
| `client` | `action` `button?` `id?` `key?` `max_chars?` `port?` `profile?` `reuse?` `script?` `target?` `text?` `timeout_ms?` `url?` `x?` `y?` | Act on the user's machine: screen, mouse, keyboard, browser |
| `shell` | `command` `cwd?` `shell?` | Run a shell command on the client machine |
| `spell_save` | `name` `post` `steps` `description?` `params?` `pre?` `target?` | Save a verified command sequence as a reusable spell |
| `spell_compose` | `name` `parts` `description?` | Combine a verified spell sequence with its checks intact |
| `spell_run` | `name` `params?` | Replay a saved spell |
| `spell_list` | - | List saved spells |
| `spell_get` | `name` | Read one saved spell in full |
| `spell_forget` | `name` | Delete a saved spell |
| `spell_export` | `name` `binary?` `params?` `path?` | Export a spell for the sentinel to run |
| `build` | - | What this node is running against the tree: binary path, sha256 and build commit, and the verdict between them (fresh, stale, edited, unknown) |
| `nodes` | - | List this node and its peers |
| `fetch` | `path` `overwrite?` `to?` | Bring a file from another node here |
| `put` | `path` `to` `overwrite?` | Send a file to another node |
| `tui_refresh` | - | Reload this session's TUI after a deploy, once idle |
| `session_debug` | `mode` `session_id?` | Set a session's recording mode (debug or default) |
| `session_fixture` | `session_id?` | Export a session as a reproducible fixture |
| `session_worktree` | `action` `path?` `session_id?` | Point this session's tools at their own checkout |
| `wave_autoflush` | `action` `binary_receipt?` `child_id?` `digest?` `evidence?` `request_id?` `revision?` `sha?` `tip?` `tree?` | Control coordinator acceptance and durable wave-end installation obligation |
| `integrate` | - | Land an orchestration worker's tested tip; never deploy |
| `resource` | `action` `evidence?` `key?` `principal?` `run?` | Inspect resource ownership and reconcile interrupted effects |
| `mcp_whatsapp_contacts` | `cursor?` `fields?` `limit?` `q?` `view?` | Which WhatsApp chat a name means, with the candidates when a name is ambiguous |
| `mcp_whatsapp_search` | `chat?` `cursor?` `direction?` `fields?` `from?` `group_by?` `has?` `kind?` `kinds?` `limit?` `order?` `q?` `since?` `until?` `view?` | Search or count WhatsApp messages by text, chat, sender, direction, media, kinds and dates |
| `mcp_whatsapp_read` | `chat` `before?` `cursor?` `direction?` `fields?` `from?` `group_by?` `has?` `kind?` `kinds?` `limit?` `since?` `until?` `view?` | Read one WhatsApp chat by JID or name, filter sent attachments, select fields or count by kind |
| `mcp_whatsapp_reactions` | `chat` `id` | Who reacted to one WhatsApp message, with which emoji |
| `mcp_whatsapp_media` | `chat` `id` | The media metadata of one WhatsApp message: mime, filename, size, sha256, duration |
| `mcp_whatsapp_download` | `chat` `id` `cached_only?` `max_bytes?` | Decrypt one WhatsApp message's media on the account node and return its file path there |
| `mcp_whatsapp_backfill` | `chat?` `count?` | Ask the phone for older WhatsApp messages so search covers the account's past |
| `mcp_whatsapp_send` | `cancel?` `chat?` `draft?` `id?` `ids?` `mentions?` `reply_to?` `text?` `until?` `wait_s?` | Send one WhatsApp message to an exact chat and answer WhatsApp's message id or its reason |
| `email_send` | `body` `subject` `to` `attachments?` `cc?` `in_reply_to?` | Send one email through the durable outbox, with the message id readable afterwards |
| `email_send_status` | `id` | Read the state of a queued email send, with its message id when delivered |
| `email_search` | `from?` `has_attachment?` `limit?` `mailbox?` `q?` `since?` `subject?` `until?` | Search every indexed email by text, sender, subject, mailbox or time window |
| `email_read` | `before?` `limit?` `mailbox?` `uid?` | Read one mailbox newest first, or one message by uid, with its attachments listed |
| `email_media` | `uid` `mailbox?` | The attachment metadata of one email, with the handle a download names |
| `mcp` | `action?` `command?` `definition?` `expected_revision?` `id?` `name?` `token?` `tools?` `url?` | List and manage MCP connectors; new or edited ones stay disabled until enabled |
| `services` | `action?` `bytes?` `definition?` `expected_revision?` `name?` `producer?` `ready_ms?` `set_role?` `source?` | List and manage long-lived WASI service components: start, stop, logs |
| `capture_inspect` | `path` `item_index?` `limit?` `offset?` `request_index?` `snapshot?` `view?` | Inspect retained model-request captures as bounded metadata before reading raw dumps |
| `web_search` | `query` `limit?` `refresh?` | Search public web sources with retained evidence |
| `web_read` | `limit?` `offset?` `pending_ref?` `ref?` `refresh?` `url?` | Read a public source or page an immutable cache ref |
| `session_send` | `idempotency_key` `session_id` `text` `delivery?` `kind?` | Send a quiet message, wake an idle session or steer an active one |
| `inbox` | `action?` `limit?` `unread?` | Inspect your durable inbox without consuming messages |
| `session_park` | `id` `node?` `reason?` | Park a session: stop its run and hold its wakes |
| `session_release` | `id` `node?` | Lift a session's park |
| `session_handover` | `from` `force?` `node?` `reason?` `to?` | Take over another session's notes, wakes and ops |
| `node_update` | `node` `action?` `commit?` `follow_up_seconds?` `id?` `reason?` `rendezvous?` | Ask another node to update itself, and read its outcome |

A guest's catalogue is `time`, `remember`, `recall`, `memories`, `subscribe`, `wake`, `wake_list`, `wake_cancel`, `notes_read`, `notes_write`, `notes_append`, `notes_compact`, `skill`, `capabilities`, `lessons`, `fleetview`, `tool_search`, `tool_call`, `spawn`, `subagent`, `sessions`, `session`, `search_messages`, `resume_session`.
<!-- /generated -->

## What the model does **not** get

The model does not receive credentials or direct, unmediated host access. It can
request side effects through tools (including shell and filesystem access for an
authorized operator). The schema is filtered and `dispatch` re-checks authority,
so inventing a tool name cannot bypass the role or subagent policy.

## Result shapes

Tools return JSON. An image returned by `read` is persisted as a reference on the tool
message, while the provider receives a following user-role image part after the complete
tool-result block. This preserves Chat Completions tool-call ordering without storing
base64 in the result. Missing, unsupported and oversized images are explicit errors.

Errors are explicit (`{"error": "..."}`), never silent
success — the model is told when something was refused (`forbidden_for_role`,
`bad_signature`, `unknown_caller`, `stale_request`, `postcondition_failed`).
