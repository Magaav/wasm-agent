//! WHO keeps this node busy, for how long, and whether the deploy may pass over them.
//!
//! MEASURED twice on the laptop this was written for (22/11, `~/.wasm-agent/sentinel/sentinel.log`): a deploy
//! request for `8082b42e` was held with `the node is busy: a run, a subagent or an operation is in flight` from
//! 10:01:24Z and ran at 10:31:48Z - thirty minutes - and it ran only after the operator parked four sessions by
//! hand and stopped one `wa chat --once`. `wa-sentinel status` said only `held: node busy`: it could not name a
//! single session, so the operator had to find them by hand, and nothing bounded the wait.
//!
//! This module is the answers that were missing, and nothing that performs anything:
//!
//!   * [`holders_from`] - the sessions (and the things that are not sessions) that keep the node from being idle,
//!     read from the ONE `/health` snapshot `status` already holds, with how long each has been busy;
//!   * [`bound_verdict`] - what the bound says about a request that has waited it: PROCEED when every holder is
//!     one the install cannot hurt, WAIT when a holder is one the request cannot be failed for, and FAIL by name
//!     only when every blocker is named.
//!
//! MEASURED (avell, 23/11 13:11Z-13:18Z and 14:37Z-15:20Z, the two bound failures this module now answers):
//!
//!   1. a worker (`run-block-images-reach-model`, session 40adee0f) was PAUSED by the node for the deploy, and
//!      the deploy then waited for that same session's queued child completion - a mutual wait, and the bound
//!      failed the request against it. A child completion of a session the node itself paused can only run
//!      after the install, so it is never something an install can hurt;
//!   2. with `WA_DEPLOY_HOLD_BOUND=0` the deploy waited 40 minutes behind three ADMITTED-AND-NOT-STARTED child
//!      completions whose sessions had already ended: the node starts no new turn while a request waits (the
//!      admission gate, `lua/core/server.lua`), so those completions were waiting for the very install that was
//!      waiting for them. Each waits on the other, with no bound. Withdrawing the request made them run within
//!      90s - which is what proves the shape;
//!   3. `7865a08e` failed at its bound with `the node reports itself busy and names no holder`, and `e9a42d20`
//!      with a holder that named no session. Neither is a fact a request can be failed for: the holder is
//!      unnamed, so nothing proves it is a turn that must run, and nothing proves it paused either.
//!
//! The rule that follows from (1) and (2): a CHILD COMPLETION never holds a deploy. It is a notification the
//! node owes a settled child, it starts after the install, and while a request waits the node refuses to start
//! it - so it is by construction waiting for the install and never for anything else.

use serde_json::Value;

/// One thing that keeps the node from being idle.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Holder {
    /// The conversation it writes, as `/health` names it. Empty when the snapshot names none - an operation or
    /// a subagent run is work the node reports without a session, and an OLDER node reports its queue that way
    /// too (the count-only shape `/health` answered before 23/11).
    pub session: String,
    /// What it is doing (`POST /chat`, `admitted, not started`, `N subagents running`, ...).
    pub label: String,
    /// How long it has been busy (or queued), in milliseconds, when the snapshot says.
    pub ms: u64,
    /// The node admitted this turn and has not started it. Not the same thing as a turn that is working, and
    /// not the same thing as one that paused: nothing has run, so no pause record can exist for it (`/health`
    /// names these under `queue_sessions`, one entry per admitted run).
    pub queued: bool,
    /// This admitted turn is a CHILD COMPLETION: the notification the node owes a session whose subagent or
    /// operation settled. It starts after an install, never before, so the install never waits on it (see the
    /// module note, measurement 2).
    pub completion: bool,
    /// The node says this RUN waited past its own queue bound (`queue_sessions.wait_bound_ms`), so it refuses it by
    /// name the moment a thread frees. Named here for the operator, and it does NOT hold the bound: waiting for it
    /// would fail an install on work that cannot begin and will not run (27/11).
    pub expired: bool,
    /// This holder is a SUBAGENT CHILD the runtime itself reports as `paused` - it stopped at its own step
    /// boundary for this install and is owed a resume, so it keeps no thread of the node busy. The node's record
    /// is the proof, exactly as a pause record is for a turn; a child the node calls `running` is not this.
    pub paused: bool,
}

impl Holder {
    fn new(session: impl Into<String>, label: impl Into<String>, ms: u64) -> Holder {
        Holder { session: session.into(), label: label.into(), ms, queued: false, completion: false, expired: false, paused: false }
    }

    pub(crate) fn admitted(session: impl Into<String>, label: impl Into<String>, ms: u64) -> Holder {
        Holder { session: session.into(), label: label.into(), ms, queued: true, completion: false, expired: false, paused: false }
    }

    /// A subagent child, named by the session it writes. `paused` is the node's own word for it (`/health`'s
    /// `subagents_detail.tasks[].state`), never this reader's guess.
    pub(crate) fn child(session: impl Into<String>, label: impl Into<String>, ms: u64, paused: bool) -> Holder {
        Holder { session: session.into(), label: label.into(), ms, queued: false, completion: false, expired: false, paused }
    }

    /// A child completion, admitted and not started. Its own constructor, because "admitted and not started"
    /// and "admitted, not started, and a completion" are the two answers the bound treats differently.
    pub(crate) fn completion(session: impl Into<String>, label: impl Into<String>, ms: u64) -> Holder {
        Holder { session: session.into(), label: label.into(), ms, queued: true, completion: true, expired: false, paused: false }
    }

    /// A RUN the node has already bounded out: named, and not a hold. It is not a completion, so no rule about
    /// completions applies to it.
    pub(crate) fn expired_run(session: impl Into<String>, label: impl Into<String>, ms: u64) -> Holder {
        Holder { session: session.into(), label: label.into(), ms, queued: true, completion: false, expired: true, paused: false }
    }

    fn counted(label: impl Into<String>, completion: bool) -> Holder {
        Holder { session: String::new(), label: label.into(), ms: 0, queued: false, completion, expired: false, paused: false }
    }
}

fn field_u64(entry: &Value, key: &str) -> u64 {
    entry.get(key).and_then(Value::as_u64).unwrap_or(0)
}

fn field_str(entry: &Value, key: &str) -> String {
    entry.get(key).and_then(Value::as_str).unwrap_or("").to_string()
}

/// How long a child has been at it, from the runtime's own `started_at` (epoch seconds, float) - 0 when the
/// snapshot does not say, which the line reports as "for an unrecorded time" rather than as a measured zero.
fn child_ms(entry: &Value) -> u64 {
    let started = entry.get("started_at").and_then(Value::as_f64).unwrap_or(0.0);
    if started <= 0.0 {
        return 0;
    }
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs_f64())
        .unwrap_or(started);
    ((now - started).max(0.0) * 1000.0) as u64
}

/// The sessions that keep this node busy, and for how long.
///
/// Reads `node_threads` (the current name) and `workers` (the name an older node answers), plus `current` - the
/// in-flight run as the aggregate view reports it - and the things that are not sessions: a non-empty `queue`
/// (turns admitted and not started) and running or queued subagents. Every one of those is work: the question
/// this answers is "is the node idle", not "is a chat running".
///
/// A node whose `/health` does not answer is not a node with no holders: the caller holds on `None` activity
/// already, so this returns what it can and never invents an idle node.
pub(crate) fn holders_from(health: &Value) -> Vec<Holder> {
    let mut holders: Vec<Holder> = Vec::new();
    let threads = health
        .get("node_threads")
        .and_then(Value::as_array)
        .or_else(|| health.get("workers").and_then(Value::as_array));
    if let Some(threads) = threads {
        for entry in threads {
            // `label` is what a node-thread is doing; a thread with none is idle and is not a holder, whatever
            // its age says (the age is the life of the thread, not of a run).
            if entry.get("label").map(|label| label.is_null()).unwrap_or(true) {
                continue;
            }
            holders.push(Holder::new(
                field_str(entry, "session"),
                field_str(entry, "label"),
                field_u64(entry, "busy_ms"),
            ));
        }
    }
    if let Some(current) = health.get("current") {
        if current.is_object() {
            let label = field_str(current, "label");
            let session = field_str(current, "session");
            // The aggregate view repeats the run the thread array already named; one line per holder.
            let known = holders.iter().any(|holder| holder.label == label && holder.session == session);
            // A RUN THIS SNAPSHOT NAMES ONLY BY SESSION IS STILL A HOLDER (23/11). MEASURED: the request for
            // 7865a08e failed at its bound with "the node reports itself busy and names no holder" while
            // `/health` answered a non-null `current` this reader threw away for having no label - it failed
            // against a holder it had itself refused to name. A run with no label is now called exactly that.
            if !known {
                let label = if label.is_empty() { "a run, with no label".to_string() } else { label };
                holders.push(Holder::new(session, label, field_u64(current, "ms")));
            }
        }
    }
    // WHICH conversations are queued, not only how many (23/11). MEASURED: a deploy for e9a42d20 was held for
    // 25 minutes behind `10 turn(s) admitted and not started` - a holder with no session, so nothing could ask
    // whether it had paused and the bound could never be satisfied. `/health` now names them under
    // `queue_sessions` (`rust/wa-capabilities/src/serve.rs`, `pending_admitted`); a NODE THAT DOES NOT is still
    // read correctly, as the single unnamed holder it can prove.
    let queue = field_u64(health, "queue");
    // The run bound the node publishes with its entries. Read, never invented: a sentinel that chose its own
    // number would be judging the node against a rule the node does not run.
    let wait_bound = health.get("queue_sessions").map(|sessions| field_u64(sessions, "wait_bound_ms")).unwrap_or(0);
    let mut listed = 0u64;
    let mut named = 0u64;
    let mut unnamed_completions = 0u64;
    let mut unnamed_other = 0u64;
    if let Some(entries) = health.get("queue_sessions").and_then(|sessions| sessions.get("entries")).and_then(Value::as_array) {
        for entry in entries {
            listed += 1;
            let session = field_str(entry, "session");
            let completion = field_str(entry, "kind") == "completion";
            // An entry with no session is counted below, in the holder that says so, rather than invented - but
            // WHICH kind it is decides whether it can hold the install, so it is not thrown away either.
            if session.is_empty() {
                if completion { unnamed_completions += 1 } else { unnamed_other += 1 }
                continue;
            }
            named += 1;
            let label = if completion { "child completion, admitted, not started" } else { "admitted, not started" };
            let waited = field_u64(entry, "waited_ms");
            // THE NODE'S OWN EXPIRY (27/11): it publishes `wait_bound_ms` beside the entries and marks a run
            // `expired`; an older node that names neither is read exactly as before.
            let expired = !completion && entry.get("expired").and_then(Value::as_bool)
                .unwrap_or(wait_bound > 0 && waited >= wait_bound);
            holders.push(if completion {
                Holder::completion(session, label, waited)
            } else if expired {
                Holder::expired_run(session, label, waited)
            } else {
                Holder::admitted(session, label, waited)
            });
        }
    }
    // A turn the node counted and did not list is a turn nothing can ask whether it paused. It is still counted,
    // exactly as before, and it holds the install until the node can name it - unless every entry the node did
    // list, and the whole remainder, is a child completion: then nothing here can be hurt by an install.
    let unnamed = queue.saturating_sub(named);
    let unlisted = queue.saturating_sub(listed);
    if unnamed > 0 {
        let completion_only = unnamed_other == 0 && unlisted == 0;
        holders.push(Holder::counted(format!("{unnamed} turn(s) admitted and not started"), completion_only));
    } else if unnamed_completions > 0 {
        // Named-count says nothing is unnamed but an entry had no session: believe the entry, not the count.
        holders.push(Holder::counted(
            format!("{unnamed_completions} turn(s) admitted and not started"),
            unnamed_other == 0 && unlisted == 0,
        ));
    }
    // A SUBAGENT CHILD, NAMED BY ITS SESSION (24/11). MEASURED (this laptop, 24/11 02:39Z, the stub node of
    // scripts/test-deploy-child.sh): a deploy held behind one running child was told
    // `(no session named)  1 subagent(s) running, 0 queued` - a holder with no session, so `paused()` could
    // not be asked about it and `bound_verdict` could only WAIT, for ever. The node now lists its live children
    // under `subagents_detail.tasks` (the runtime's own view: session, profile, state, since when), and each
    // one is a holder this reader can name and judge - a child that `state: paused` has let go of the node, and
    // one that is `running` is work an install would interrupt, by name.
    let mut children = 0u64;
    if let Some(tasks) = health
        .get("subagents_detail")
        .and_then(|detail| detail.get("tasks"))
        .and_then(Value::as_array)
    {
        for entry in tasks {
            let session = field_str(entry, "session_id");
            // A child the runtime cannot name is not invented as one: it falls through to the counted holder
            // below, which is exactly the older behaviour.
            if session.is_empty() {
                continue;
            }
            let profile = field_str(entry, "profile");
            let label = if profile.is_empty() { "subagent child".to_string() } else { format!("subagent {profile}") };
            let paused = field_str(entry, "state") == "paused";
            // Only a child that is NOT paused is one of the node's running/queued counts. Counting a paused one
            // here would hide an unnamed running child: running 1 (unnamed) + paused 1 (named) would leave
            // nothing unnamed, and the bound could pass over work in flight (orchestrator's read, 30/11).
            if !paused {
                children += 1;
            }
            holders.push(Holder::child(session, label, child_ms(entry), paused));
        }
    }
    if let Some(subagents) = health.get("subagents").and_then(Value::as_object) {
        let running = subagents.get("running").and_then(Value::as_u64).unwrap_or(0);
        let queued = subagents.get("queued").and_then(Value::as_u64).unwrap_or(0);
        // The counts are the authority on HOW MANY; the list decides how many of them are named. A node that
        // names all of them leaves only holders a reader can judge; a node that names fewer (or none, an older
        // node) still reports the remainder as the anonymous holder it can prove - never dropped, never
        // invented.
        let unnamed = (running + queued).saturating_sub(children);
        if unnamed > 0 {
            let named_running = running.saturating_sub(children.min(running));
            let named_queued = queued.saturating_sub(children.saturating_sub(running));
            holders.push(Holder::new("", format!("{named_running} subagent(s) running, {named_queued} queued"), 0));
        }
    }
    // AN OVERDUE OPERATION IS WORK, AND IT NAMES NOBODY (23/11). `activity_of` calls the node busy on
    // `operation_overdue` alone; this reader pushed no holder for it, so `status` said "busy" and named
    // nobody, and a request past its bound failed against a report it could not read. Named here, as the thing
    // it is: work the node reports without a session.
    // EVERY UNSETTLED OPERATION IS NAMED (factory-boring item 19, 13/12). `activity_of` calls the node busy on any
    // unsettled entry of `operations`, and this reader named none of them, so a deploy held behind an operation
    // said "busy ... names no holder" - measured: the operation was the requesting session following its own
    // deploy. Each entry is a holder: the session that owns it, and the operation id with its state.
    let mut named_operation = false;
    if let Some(operations) = health.get("operations").and_then(Value::as_array) {
        for entry in operations {
            if entry.get("settled").and_then(Value::as_bool) == Some(true) {
                continue;
            }
            let id = field_str(entry, "operation_id");
            let state = field_str(entry, "state");
            let label = format!("operation {} ({})", if id.is_empty() { "with no id" } else { id.as_str() },
                if state.is_empty() { "no state" } else { state.as_str() });
            holders.push(Holder::new(field_str(entry, "session"), label, field_u64(entry, "elapsed_ms")));
            named_operation = true;
        }
    }
    if health.get("operation_overdue").and_then(Value::as_bool) == Some(true) && !named_operation {
        holders.push(Holder::new("", "an operation is overdue", 0));
    }
    holders
}

/// The holders in one line, for the hold reason: who and what, never for how long (the reason is recorded on every
/// tick, and a duration would make every tick a new reason).
pub(crate) fn named(holders: &[Holder]) -> String {
    let names: Vec<String> = holders.iter().take(6).map(|holder| {
        if holder.session.is_empty() { holder.label.clone() } else { format!("session {} {}", short(&holder.session), holder.label) }
    }).collect();
    let more = holders.len().saturating_sub(names.len());
    if names.is_empty() { return "no holder named".to_string(); }
    if more > 0 { format!("{} and {more} more", names.join(", ")) } else { names.join(", ") }
}

/// `/health` as the request that asked for this deploy sees it: the unsettled operations of the REQUESTING session
/// are not counted (factory-boring item 19). Measured 13/12: `wa factory deploy` ran in a managed operation of the
/// session that asked for the install and followed it, so the install waited on the operation that was waiting for
/// the install. That session asked for the node to be replaced; its own operations end with it by its own choice.
/// Returns the body and the operations it discounted (by id), so the hold line can say so.
pub(crate) fn without_requester(health: &Value, requester: &str) -> (Value, Vec<String>) {
    let mut body = health.clone();
    let mut discounted = Vec::new();
    if requester.is_empty() {
        return (body, discounted);
    }
    if let Some(operations) = body.get_mut("operations").and_then(Value::as_array_mut) {
        operations.retain(|entry| {
            let mine = entry.get("session").and_then(Value::as_str) == Some(requester);
            if mine { discounted.push(field_str(entry, "operation_id")); }
            !mine
        });
    }
    (body, discounted)
}

/// The session id as an operator reads and types it: eight characters, the way `wa sessions` and every refusal
/// in this tree print one. `""` stays `""`, so a holder without a session says so instead of looking truncated.
fn short(session: &str) -> String {
    session.chars().take(8).collect()
}

/// How long, in the coarsest unit that still says something - the same shape `age` uses for a request.
fn duration(ms: u64) -> String {
    let seconds = ms / 1000;
    if ms == 0 {
        "for an unrecorded time".to_string()
    } else if seconds < 60 {
        format!("{seconds}s")
    } else if seconds < 3600 {
        format!("{}m", seconds / 60)
    } else {
        format!("{}h", seconds / 3600)
    }
}

/// One line per holder for `wa-sentinel status`: which session, what it is doing and for how long, and - when the
/// caller can say - whether that session has paused for the waiting deploy.
///
/// `paused(session)` answers "did this session record that it paused for THIS request" (the caller owns the
/// request's own time, so a record left by an earlier deploy cannot answer for this one).
pub(crate) fn holder_lines<F>(holders: &[Holder], paused: F) -> Vec<String>
where
    F: Fn(&str) -> bool,
{
    holders
        .iter()
        .map(|holder| {
            let who = if holder.session.is_empty() {
                "(no session named)".to_string()
            } else {
                format!("session {}", short(&holder.session))
            };
            let state = if holder.session.is_empty() {
                ""
            } else if holder.completion {
                // Neither \"working\" nor \"paused\": it has not started, and it is the one kind of not-started
                // turn an install cannot hurt (module note, measurement 2).
                "  not started yet, and does not hold the deploy"
            } else if holder.paused {
                // The runtime's own word: this child stopped at its step boundary for the install and is owed a
                // resume. It is not working, and it is not the reader's guess either.
                "  paused for the deploy"
            } else if holder.queued {
                // "working" would be a lie about a turn that has not run a single step.
                "  not started yet"
            } else if paused(&holder.session) {
                "  paused for the deploy"
            } else {
                "  working"
            };
            format!("  busy     {who}  {} {}{state}", holder.label, duration(holder.ms))
        })
        .collect()
}

/// What the bound says about a request that has waited it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Verdict {
    /// Every holder is one the install cannot hurt: a session that paused for this request, or a child
    /// completion that starts after it. The request proceeds.
    Proceed,
    /// Nothing here is a blocker this request can be FAILED for: a holder that names no session, or a node that
    /// names no holder at all. The request keeps waiting, past its bound, and the line says so. Unknown is not
    /// yes - and it is not a failure either.
    Wait(String),
    /// Every blocker is NAMED (a session still working, or a named turn admitted and not started). The request
    /// fails by name, and the caller re-queues it once for the next quiet moment.
    Fail(String),
}

/// Whether a held request may proceed even though the node says it is busy.
///
/// `Proceed` when every holder is a session that has recorded a pause for this request, or a child completion.
/// `Fail(reason)` only when every blocker is named, naming the first one, because "still held" has to be
/// actionable. `Wait(reason)` when a holder is unnamed: nothing proves such a holder is a turn that must run,
/// and nothing proves it paused - so the request is never failed on it (23/11: a request failed at its bound
/// with "the node reports itself busy and names no holder").
///
/// The bound is a wall on waiting, never a licence to kill a turn: a holder that is working is reported, not
/// overridden.
pub(crate) fn bound_verdict<F>(waited_seconds: u64, bound_seconds: u64, holders: &[Holder], paused: F) -> Verdict
where
    F: Fn(&str) -> bool,
{
    if waited_seconds < bound_seconds {
        return Verdict::Wait(format!("the hold bound is {bound_seconds}s and {waited_seconds}s have passed"));
    }
    if holders.is_empty() {
        // The node reported busy and named nothing: the bound is not a licence to stop a node that will not say
        // why, and it is not something to fail a request for either.
        return Verdict::Wait("the node reports itself busy and names no holder".to_string());
    }
    let mut unnamed: Option<String> = None;
    let mut named: Option<String> = None;
    for holder in holders {
        // A CHILD COMPLETION NEVER HOLDS THE INSTALL (23/11, the module note): it starts after it.
        if holder.completion {
            continue;
        }
        // A CHILD THAT THE RUNTIME REPORTS AS `paused` HAS ALREADY LET GO (24/11): it stopped at its own step
        // boundary for this install and the node owes it a resume, which happens after the swap. Passing over it
        // is the same act as passing over a session that recorded a pause - the proof is the runtime's record
        // instead of the session's own file.
        if holder.paused {
            continue;
        }
        if holder.session.is_empty() {
            unnamed.get_or_insert_with(|| format!(
                "the holder `{}` names no session, so nothing proves it paused", holder.label));
            continue;
        }
        // A TURN THAT HAS NOT STARTED IS NOT ONE THAT PAUSED. A pause record is written by a running turn at a
        // step boundary (lua/core/deploy_pause.lua), so a queued turn can never have one for this request - and
        // passing over it would start work under an install. It is reported, by name, and the request fails.
        if holder.queued {
            // EXPIRED IS NOT A HOLD (27/11): the node said this run waited past its own bound and refuses it by
            // name at the next free thread, so failing the install on it would fail on work that cannot start.
            if holder.expired { continue; }
            named.get_or_insert_with(|| format!(
                "session {} has a turn admitted and not started ({})", short(&holder.session), holder.label));
            continue;
        }
        if !paused(&holder.session) {
            named.get_or_insert_with(|| format!(
                "session {} is still working ({})", short(&holder.session), holder.label));
        }
    }
    if let Some(why) = unnamed {
        return Verdict::Wait(why);
    }
    match named {
        Some(why) => Verdict::Fail(why),
        None => Verdict::Proceed,
    }
}
