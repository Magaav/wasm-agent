# The turn feed: the model's own complaints become the queue

Only actual harness friction warrants an optional `<turn>` block. A clean answer needs no
retrospective. Missing feedback is not a measurement of success. The answer is never stripped;
`turn_journal.split` parses the same bytes the reader sees. Mission resume and amendments rely on
run state or a matching runner exit receipt, never the model printing a tag.

`wa turns` is the reader. It reads `turn_notes` from the journal on this node and, over the mesh, on every
peer that answers; groups the ones that describe the same problem; ranks the groups by session reach, observed cost and
recency; and prints a brief per group: **problem**, **evidence**, **acceptance**.

```text
wa turns                            the top 10 clusters, all time
wa turns --since 24h                only notes written in the last day
wa turns --since 7d --top 25        a week, top 25 groups on the page
wa turns --json --no-digest         the machine form, no file written
wa turns digest --since 24h         write today's digest and print its path
wa turns --day 2026-12-20 --top 10 --json   ten daily themes
wa turns --since 7d --no-peers --limit 100 --observations --json --no-digest
wa turns --since 7d --cursor TOKEN --limit 100 --observations --json --no-digest
wa turns fixed <issue> --sha <commit> [--mission NAME]   link a fix and its mission
wa turns unfixed <cluster>                take the marker back
wa turns markers                          what is marked, and by which commit
```

## What a note is

The block, in the message that closes a turn:

```text
<turn>
tool: wa turns
cost: 2 extra rounds
hurt: A full report hid older notes; return a continuation cursor.
</turn>
```

`turn_journal.split` owns the grammar for both the journal and the report. Tags open a line,
close outside code fences and never change the answer. `what buys` and `what it buys` name the
same field; historical `what hurt`/`what it buys`/`focus` and one-line notes still parse. A fenced
example or an incomplete block is not feedback. No prompt or model-specific instructions are needed.

**Quiet is counted, not ranked.** `turnfeed.is_quiet` recognizes whole abstentions, including
`none`, “No new harness friction to report” and “Nothing in wa got in my way this turn”. A specific
focus or an unrecognized qualification stays in the queue. This is conservative language matching,
not semantic classification: review mixed replies and novel wording. Missing notes are not quiet notes.

Ranked reports page through up to 2,000 local journal notes; `--day` pages through up to 500.
`--limit` lowers the page size; `--top` limits groups or themes, not note counts. Follow `next_cursor`
with the same `--since` or `--day` until absent. A local cursor pins the lower time bound and resumes
strictly before the last `(at,id)` pair. It does not repeat peer results. Continue capped peers on
those nodes (see `failures`). Rankings, totals remaining and fix counts describe a page; they are
not a ranking of unseen history. Use `--observations --json` on ranked reports for individual redacted
records. Continuations do not overwrite the first page's daily digest.

## What one record holds

The journal is authoritative. The writer stores the original note block with run/session/message
IDs, timestamp, build, mode, model and parsed fields. Identical nonempty `(session,build,tool,hurt)`
observations are suppressed. A new build can report the same problem. Launcher markers bind the
mission name once; plain titles and worktree paths are not report labels. Missing older fields are
unknown, not inferred from a different session. Transcripts are not reparsed or backfilled; message
IDs link to available telemetry. Compaction can remove measurements, not the journal note.

| field || field | where it comes from |
| --- | --- |
| `node`, `session`, `message`, `seq`, `at` | the ledger row the note was found in |
| `mission`, `tool`, `reported_cost` | launcher name when known, affected tool and model estimate (not ranking inputs) |
| `model` | recorded journal model, falling back to the last non-failed `model_call` in this reply's trace, or a direct `model`/`context.model`; `unknown` if absent or unsafe |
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

So "why are these together?" has one answer, printed with the cluster: the signals it names. A cluster is a presentation group, not a permanent key. `issues` lists its stable complaint IDs;
`id` identifies the displayed (latest) example. An ID hashes the normalized tool and focus (or hurt
when focus is absent), not the page's vocabulary, measured cost or mission. A paraphrase may form a
new issue. `missions` lists the known mission names contributing evidence.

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
model fields and excludes quiet notes from themes. It counts the **journal page** (session/build/tool/hurt
repetitions are suppressed at write time; at most 500 per day), not the transcript window. These are reported observations, **not** failure
rates: there is no denominator of all model calls, and task mixes and builds differ. Attribution
uses the recorded trace label, not verification of what a provider served. Older peers can report
older attribution rules. Check `capped` and `failures` before comparing windows.

A tie in score breaks towards the newer cluster, then by id, so two runs over the same ledger print the
same order.

## Closing the loop: fixed, still hurting, quiet

Use `wa turns fixed <issue> --sha <commit> --mission <name>` after verifying the landed fix.
A marker is not inferred from a branch name. The `fixes` map is independent of `--top` and counts
matching observations strictly after the commit time (`git show -s --format=%ct`). `still_hurting`
means recurrence, `partial` means incomplete coverage, and `not_seen_in_window` is not proof of a fix.
Existing six-digit cluster markers still match their historical cluster fingerprint when available.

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
