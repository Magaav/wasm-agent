# Evidence-first history search

History is retrieved on demand; no memory injection, model call, background indexer,
vector store or transcript rewrite is introduced. `messages` remains canonical and
its existing SQLite FTS5 index supplies lexical candidates. Distilled facts and the
external inbox remain separate (`MEMORY.md`).

## Reading a thread without a keyword

| Question | Call |
| --- | --- |
| What did the reader ask, from the beginning? | `session({session_id, view:"operator", after_seq:0})` |
| What was asked and answered most recently? | `session({session_id, view:"dialogue"})` |
| What did a worker report? | `subagent({action:"session", id, view:"dialogue"})` |
| What requests came in during a time window? | `search_messages({scope:"operator", after, before})` |
| Which model answered? | `sessions({})` shows `last_reply_seq` and, when recorded, `last_reply_model`. The dialogue row carries its own `model`; neither inherits an earlier turn's model. |
| What is still running? | `session({session_id, view:"state"})` for your own thread as master, not an inference from the last reply. |

`dialogue` selects requests and final assistant text, not commentary, tool calls,
results or summaries. `operator` selects just request candidates and excludes
child assignments. Selection uses stored phases and reserved notification prefixes
(including self-wakes, Sentinel, child completions and run failures). This is a
**reading aid, not proof of authorship or authorization**: old unmarked automation
can look like a request, and pasted notices can look automated. Inspect `full` for
all context. A child dialogue marks its inputs `delegated`. Image counts are not
image contents. No view reruns a call or changes the transcript.

Pages are chronological, newest page first unless `after_seq` is supplied. Pass
`next_after_seq` as `after_seq` or `next_before_seq` as `before_seq` with the same
view. Selection and cursors use the **filtered** rows; gaps in sequence numbers are
normal. `before` / `after` on `session` are **counts** around `around_seq`, not
cursors or dates. The anchor and any requested IDs must belong to the view.

Timeline views default to 50 rows before the encoded byte budget. `content` is an
exact UTF-8 prefix (up to 1,000 bytes), `content_bytes` the original body size and
`content_truncated` says whether more text exists. `at_local` is the reading node's
local time with offset; `created_at` is unchanged. Follow `evidence` for the full
row, including any image or tool artifact references. Byte paging an explicit
projection identifies the selected encoding, not a full-row hash.

## Search contract

`search_messages` defaults to `scope:dialogue`, `view:snippets`. Dialogue means
user and assistant prose, excluding known automated user records. Keyword search
also retains assistant commentary. `scope:operator` searches request candidates.
`scope:evidence` searches tool results except native retrieval echoes; `scope:all`
preserves unrestricted historical investigation, including summaries and retrieval
results. Roles, exact session/tool names and inclusive Unix-second dates filter
BEFORE top-k selection. Filters never expand the caller's existing account authority.

Queries remain safe AND-of-quoted-terms lexical searches; `match:phrase` explicitly
requests one quoted FTS phrase. Case and diacritics follow SQLite unicode61, not a
new English stemmer or guessed synonym list. `sort:newest` is explicit; relevance
uses BM25 with deterministic date/id ties. Scores are lexical evidence, not truth,
authorization or calibrated semantic confidence.

By default a session contributes at most two **keyword** hits, so long runs cannot monopolize
results. `group_by:message` disables this presentation diversity. No rows are
merged or deleted. Every hit retains its exact session/message/sequence identity.
Native retrieval tool names are excluded only in the evidence scope; `all` can
inspect them. This prevents feedback from copied search results without stripping
user quotations or guessing that two independent occurrences are duplicates.

With an exact `session_id` or inclusive `after` / `before` (Unix seconds), omit
`query` or pass `"*"` to browse without FTS. This returns `match:"timeline"`,
newest first and grouped by message unless explicitly grouped by session. Use the
sequence cursors above for a stable walk of one thread. An unscoped wildcard or
empty search names the missing filter instead of claiming there are no matches.

Snippet views quote a contiguous original passage around a lexical match, with
Unicode-character coordinates, original byte size, explicit omission, and an exact
`session` reference. Short bodies remain complete. The encoded response is bounded
before the generic tool projector, and reports a continuation instead of dropping
whole hits. A 16 KB encoded page and 1,000-byte per-hit excerpt are discovery
presentation bounds, not transcript retention or agent reasoning caps; `byte_limit`,
`limit`, pagination and exact retrieval control further inspection. `view:full` and `view:compact` remain available explicitly. They may
return oversized-message references rather than silently cutting a row. Full exact
row JSON and associated original tool artifacts remain retrievable as before.

`has_more` is established by an extra selected hit; `next_offset` continues live
ranking. Pages are not a frozen corpus: newly appended/replicated history may
change ranks. This is explicit rather than a false completeness or snapshot claim.
A response's `returned` is not the corpus match count. No query result cache can
hide an appended correction.

## Follow the source

`session` accepts `around_seq`, with `before`/`after` neighbour counts, to show a
chronological window centred on a hit, including nonmatching corrections and
outcomes. Existing exact-row and before-sequence pagination remain intact.
`message_ids` fetches a same-session batch of selected originals in one call.
Every referenced row is checked against the authorized session; a mixed batch
with a missing/foreign row refuses atomically. Oversized bodies retain exact-row
references. Inspect originals before treating excerpts as execution settlement.

If a centered window cannot fit, it keeps the anchor and adjacent rows with
continuations on each available side. A batch (up to 20 IDs) validates **every**
ID first, then returns a chronological prefix; pass `remaining_message_ids` back
as `message_ids`. `requested` and `returned` distinguish partial pages. On full
and compact pages `omitted` can mean the diagnostics did not fit even when the
text is complete. `content_truncated` describes the text alone.

## Tool-call projection

`session` and owned child-session inspection accept explicit
`view:tool_calls`. It returns exact call IDs, names and raw arguments, tool-result
content, phase/status/timing and full-original evidence references. Assistant
prose, encrypted reasoning, traces, images and accounting are explicitly omitted;
this is a projection, not a rewritten transcript or sufficient general dialogue
context. Full remains the default and full originals remain accessible.

SQL selects only projection columns, so an 84 KiB encrypted-reasoning field cannot
crowd out a 1 KiB call list or consume parsing/I/O just to discard it. Exact
projection byte paging is labelled `tool_calls_message_json`; its version hashes
that projection, never masquerades as the full-original hash. Ownership and all
batch/cursor checks remain unchanged. Oversized arguments/results still have
explicit continuations; no argument is silently clipped.

## Performance and risk

The SQL candidate phase selects identities/ranks, not `t.*`; snippet/body loading
occurs only for selected page rows. Grouping still ranks matching metadata across
the query's authorized corpus: broad common-word searches can cost more than a
narrow query. No instant-latency guarantee is made. Measure cold and warm latency,
returned bytes, known-source recall and actual evidence access together.

Changing the model-facing default risks missing tool-only evidence or context just
outside an excerpt. Mitigations are explicit scopes, full access, source references,
centred context and regression cases for corrections, no-match queries, Unicode,
large tools, echo recursion and guest ownership. No claim of paid-model task-quality
or token-cost equivalence follows from deterministic retrieval tests.

## Focused verification

`node scripts/test-history-search.cjs <wa-binary> <fresh-evidence-directory>` runs
private native Lua/SQLite checks, retains exact logs and a receipt, and performs
an embedding freshness check when the binary was built from this source. Its
`--post` mode verifies the retained hashes without rerunning effects. The optional
`--history-db <path>` takes a read-only SQLite backup into private evidence for a
model-free historical replay; it never mutates the live database or prints message
bodies. Keep that snapshot private. No full release gate is implied.

Observed evaluation: [measurements/history-search-20261008.json](measurements/history-search-20261008.json).
740 native deterministic checks passed (0 skipped), including disk/embedded modes
and a 64,776-message private snapshot. Warm 12-sample interleaved `benchmark Pi`
median: old 23.90 ms / 238,499 returned bytes (17/20 hits tools), new 11.43 ms /
10,353 bytes (12 dialogue hits, all source-exact). Broad `benchmark` median was
slightly slower, 25.09 -> 26.70 ms. This is source retrieval, not model-answer
quality or tokenizer/cost proof; process-cold is not OS-cache-cold. Five unchanged
session/window/ownership/recovery/efficiency suites also passed. Self-review only.

Ideas inspected at pinned GitHub revisions: CASS `62adb75e` (preview/source split),
deja-vu `32f4dbb2` (retrieval echo contamination and role policy), QMD `93d211f9`
(match-centred excerpts), claude-mem `71ddd117` (timeline/batch drill-down), and
obra/episodic-memory `7e065193` (exchange-level retrieval). These are design leads,
not adopted dependencies, copied ranking constants or performance evidence.
