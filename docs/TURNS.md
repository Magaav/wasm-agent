# The turn feed: the model's own complaints become the queue

Every answer this node produces ends with a `<turn>` block - what hurt the reasoning, what removing it
would buy, and the one harness optimisation the turn exposed (`lua/core/agent.lua`, the `turn` prompt
section). Every real fix this fleet landed began with one of them: an empty connector schema, a value
buried in an evidence envelope, `json_number_invalid` from a no-argument call, nameless tool calls, a
resumed turn re-deriving work that was already in flight. Until now they were found by a human reading
transcripts by chance.

**The block stays in the answer.** It used to be cut out of what the reader sees and kept only in the
ledger; that was over-engineering for a temporary signal (Victor, 19/11 09:15: "once we mature the
harness we just remove it"). `turn_journal.split` therefore PARSES the note and returns the
answer unchanged - `visible` is the text it was handed, byte for byte - so the answer a
reader gets, the answer a parent reads and the answer the ledger keeps are one text. The run journal
still records the row (session, mission, build, mode, the three fields and the block), which is what
the readers below work from.

`wa turns` is the reader. It parses the notes out of the ledger on this node and, over the mesh, on every
peer that answers; groups the ones that describe the same problem; ranks the groups by session reach, observed cost and
recency; and prints a brief per group: **problem**, **evidence**, **acceptance**.

```text
wa turns                            the top 10 clusters, all time
wa turns --since 24h                only notes written in the last day
wa turns --since 7d --top 25        a week, the whole list
wa turns --json --no-digest         the machine form, no file written
wa turns digest --since 24h         write today's digest and print its path
wa turns fixed <cluster> --sha <commit>   mark a cluster fixed by that commit
wa turns unfixed <cluster>                take the marker back
wa turns markers                          what is marked, and by which commit
```

## What a note is

The block, in the message that closes a turn:

```text
<turn>
**what hurt** — what in this turn damaged the reasoning, and what would have removed it
**what it buys** — fewer steps, or only better context, with a number
**focus** — exactly one harness optimisation
</turn>
```

`turn_journal.split` owns the grammar for both the journal and the report. Tags open a line,
close outside code fences and never change the answer. `what buys` and `what it buys` name the
same field; lean `tool`/`cost`/`hurt` notes and unlabelled one-line notes also parse. A fenced
example or an incomplete block is not feedback. No prompt or model-specific instructions are needed.

**Quiet is counted, not ranked.** `turnfeed.is_quiet` recognizes whole abstentions, including
`none`, “No new harness friction to report” and “Nothing in wa got in my way this turn”. A specific
focus or an unrecognized qualification stays in the queue. This is conservative language matching,
not semantic classification: review mixed replies and novel wording. Missing notes are not quiet notes.

A window holds at most 2,000 notes on one node, and when it holds more **the newest are the ones read**.
The report then says so on a `capped:` line ("the newest 2000 of N"), and `--json` carries `capped`
with the cap and the total; a report with no such line read the whole window.

## What one record holds

The record is **derived from the ledger on every run**, not copied into a second table: the note is
already stored there (with its session, its time and its model in the turn's own trace), and a
normalized copy would be a stale replica of the source of truth - the failure this repository's memory
rule is written against. What persists is what the ledger cannot hold: the daily digest
(`<config>/reports/turns-<date>.md`) and the fix markers (`<config>/turns/fixed.json`).
`wa turns --json` returns one document, including the digest path or error unless `--no-digest`.
The following fields belong to individual observations, not a transcript export.

| field | where it comes from |
| --- | --- |
| `node`, `session`, `message`, `seq`, `at` | the ledger row the note was found in |
| `model` | the last non-failed `model_call` in this reply's trace, or a direct `model`/`context.model`; `unknown` if absent or unsafe |
| `hurt`, `buys`, `focus`, `quote` | the note, **redacted** (see below), capped at 1200 bytes |
| `measured.steps`, `.tool_calls`, `.tool_errors`, `.retries`, `.tokens` | the turn's span in `messages`: every row after the user's message up to and including the answer |
| `cost`, `delta` | `tool_errors + retries + floor(steps/10)`; separately, the largest stated numeric `5 → 2` or `5 -> 2` difference in the note |

`steps` here counts assistant rows in the span. The counters measure work **around** the report,
not time wasted or work attributable to a defect. `delta` is a claim, not a measured saving; zero
can mean no arrow was present. A claim cannot affect priority.

## Grouping: deterministic, explainable, no model call

Each note is reduced to **named signals** - tool and capability names, snake-cased error codes, file
paths (weight 3) - and ordinary words (weight 1).

* A signal that appears in **three quarters** of the notes cannot name a group; it is the shape of the
  fleet's prose, not the shape of the problem (`scripts/fast.sh` and `bash` are in most notes here).
  The filter needs at least five notes before it applies, because in a handful "three quarters" is every
  pair.
* A bare file name that is the tail of exactly one full path in the run **is** that path: `fast.sh` and
  `scripts/fast.sh` are one signal, and a name that matches several paths is left alone.
* A note joins the cluster it is most similar to when they share a named signal and at least a fifth of
  their weight (Dice coefficient), or when half their weight agrees on words alone. Otherwise it starts
  its own.

So "why are these together?" has one answer, printed with the cluster: the signals it names. The
cluster's id is a short hash of those signals - **content-derived**, so the same problem seen on another
node or another month answers with the same id, which is what makes a `fixed` marker addressable.

## Ranking

`score = (distinct sessions + rank_cost) × recency`.

* `rank_cost` sums each session's **peak** observed cost for this issue. Repeating an observation
  forty times in one session does not create forty independent witnesses. A new occurrence can
  refresh recency or raise the peak. Session IDs are not people; child sessions count separately.
* `count` and `cost` still sum all observations and their measured costs. JSON also exposes
  `measured` totals and `claimed_delta` separately. Even from older peers, rank uses counters,
  not a cost field that may include a claim. Missing counters contribute no measured weight.
* `recency` is `1 + 1/(1 + age_days/7)`, from the most recent occurrence (2 today, approaching 1).

`wa turns --since 7d --json --no-digest` includes a sorted `models` array for the whole collected
window before `--top` and in each cluster. Each row has `model`, `notes`, `quiet` and distinct
`sessions`; cluster counts cover ranked notes only. A session switching models can appear in both.
The terminal and digest show window coverage too. `--day YYYY-MM-DD` reports the same
model fields and excludes quiet notes from themes. It counts the **journal page** (session/tool/hurt
repetitions are suppressed at write time; at most 500 per day), not the transcript window. These are reported observations, **not** failure
rates: there is no denominator of all model calls, and task mixes and builds differ. Attribution
uses the recorded trace label, not verification of what a provider served. Older peers can report
older attribution rules. Check `capped` and `failures` before comparing windows.

A tie in score breaks towards the newer cluster, then by id, so two runs over the same ledger print the
same order.

## Closing the loop: fixed, still hurting, quiet

A marker is two facts: which cluster, and **the time of the commit that claims it** (`git show -s
--format=%ct`, resolved when the marker is written). The report then counts the cluster's notes newer
than that time:

```text
status: unfixed
status: still hurting: 2 note(s) after 4dd6ddee (1.4 days since the fix)
status: quiet since 4dd6ddee (6.0 days)
```

A node with no repository to ask records `at_source: marked_at` and says *"mark time: no repository
here"* rather than pretending the mark time is the commit's. Markers live on the node that wrote them
(`<config>/turns/fixed.json`), never in a repository, and are removed with `wa turns unfixed`.

## Privacy

Notes are the model's own words about the harness, but a model writes "the message said ..." and that
message may be somebody else's. Every record is redacted **at collection**, so no later surface - the
terminal, the digest, a peer's answer - can print what was stripped:

| rule | what it removes |
| --- | --- |
| `notice` | a `[Sentinel notice]` body |
| `bearer`, `key` | `Bearer <token>` and `sk-...` credentials |
| `email` | addresses, replaced by `<email>` |
| `phone` | 9+ digit numbers, replaced by `<phone>`; dates and clock times are protected first |
| `payload` | a field carrying a person's message (`From:`, `Subject:`, `jid:`, `body:`, `text:` ...) |
| `quoted` | any quotation of 24 characters or more, replaced by `<quoted>` |

The digest never contains a transcript, a message body or a third-party payload: it contains tool names,
error codes, file paths, counts, and the model's own sentences with the above removed. The same holds for
the peer capability - a peer answers its **own** notes, already redacted, and never a transcript.

## The peer half

`wa turns` asks every online peer for its notes through the mesh, with the capability `turns` (graded
`read`: the handler opens the ledger for `SELECT` and writes nothing). It is admitted for a managed node
and for a roster+grant decision, and it may travel inside a code-mode read set and a `calls` batch.

A peer that does not answer is **named** in the report (`peer <name>: not collected (<reason>)`) rather
than skipped: a fleet report that silently covers one node is a report about that node only.
`--no-peers` reports this node alone; `--nodes a,b` picks peers by name.

## The digest

Every report also writes today's digest to the node's reports directory
(`<config>/reports/turns-<YYYY-MM-DD>.md`), the same ranking as markdown for a reader who was not at the
terminal. `WA_TURNS_REPORTS` and `WA_TURNS_STATE` relocate the digest and the marker store (the suites use
them; an operator keeping a second range can too).

## What this is not

It does not decide anything. It ranks what the models reported and measures whether a cluster went quiet
after the commit that claims it; the fix, the mission and its acceptance are still a human's or a
session's call. `docs/HARNESS-EVALUATOR.md` is the sibling evidence: that one freezes a task and replays
it against a candidate binary, this one reads what the sessions already said about the harness.
