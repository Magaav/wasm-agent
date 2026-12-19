//! What `wa-sentinel status` names, and what the bound may pass over - as literals, without a live node.
//!
//! The concern, in the words it was measured in (22/11, `~/.wasm-agent/sentinel/sentinel.log`): the deploy for
//! `8082b42e` was held with `the node is busy: a run, a subagent or an operation is in flight` from 10:01:24Z and
//! ran at 10:31:48Z - thirty minutes - and it ran only after the operator parked four sessions by hand. The status
//! line named no session and the wait had no bound.
//!
//! Falsification, each run by hand:
//!
//!   * make `holders_from` return an empty vector (the pre-22/11 behaviour: "held: node busy" and nobody named) -
//!     `who_holds_the_node_and_for_how_long` and `holder_lines_name_the_session_and_its_duration` fail;
//!   * make `bound_verdict` ignore `paused` (proceed whatever is running) - `the_bound_passes_over_paused_sessions_only`
//!     fails on the still-working holder it would have stopped the node under;
//!   * drop the `at >= since` test in `paused_since` (any old pause counts) -
//!     `a_pause_record_counts_only_for_the_request_it_was_written_for` fails.

use super::*;

fn health(body: &str) -> Value {
    serde_json::from_str(body).expect("a health literal")
}

/// 1. Two sessions working, one thread idle, one turn queued and a subagent: every one of them is work, and the
/// sessions are NAMED with how long they have been at it.
#[test]
fn who_holds_the_node_and_for_how_long() {
    let body = health(
        r#"{"ok":true,"queue":1,
             "node_threads":[
               {"id":0,"session":"8082b42e-1111-2222-3333-444455556666","label":"POST /chat","state":"busy","busy_ms":134000},
               {"id":2,"session":"deadbeef-1111-2222-3333-444455556666","label":"POST /chat","state":"busy","busy_ms":9000},
               {"id":5,"session":null,"label":null,"state":"busy","busy_ms":999999}],
             "current":{"label":"POST /chat","ms":134000,"session":"8082b42e-1111-2222-3333-444455556666"},
             "subagents":{"queued":1,"running":2,"active":3}}"#,
    );
    let holders = holders::holders_from(&body);
    let sessions: Vec<&str> = holders.iter().map(|holder| holder.session.as_str()).collect();
    assert_eq!(&sessions[..2],
        &["8082b42e-1111-2222-3333-444455556666", "deadbeef-1111-2222-3333-444455556666"],
        "both working sessions are named: {holders:?}");
    assert_eq!(holders[0].ms, 134_000, "and how long each has been busy: {holders:?}");
    assert!(
        holders.iter().any(|holder| holder.label == "1 turn(s) admitted and not started"),
        "a queued turn is work too: {holders:?}"
    );
    assert!(
        holders.iter().any(|holder| holder.label == "2 subagent(s) running, 1 queued"),
        "and so is a subagent: {holders:?}"
    );
    assert_eq!(holders.iter().filter(|holder| holder.label == "POST /chat").count(), 2,
        "the idle thread is not a holder, and `current` does not duplicate the thread array: {holders:?}");
}

/// 2. An idle node holds nothing, and a thread that is merely old is not work: `label` is what a node-thread is
/// DOING, and the age is the life of the thread.
#[test]
fn an_idle_thread_is_not_a_holder() {
    let body = health(
        r#"{"ok":true,"queue":0,"current":null,
             "node_threads":[{"id":0,"session":"aaaa","label":null,"state":"busy","busy_ms":600000}],
             "subagents":{"queued":0,"running":0,"active":0}}"#,
    );
    assert!(holders::holders_from(&body).is_empty(), "an idle thread is not a holder");
}

/// 3. The older key is read: this sentinel supervises nodes that predate `node_threads`, and a holder it cannot
/// see is a bound that would pass over a working turn.
#[test]
fn the_older_workers_key_is_read() {
    let body = health(
        r#"{"ok":true,"queue":0,"current":null,
             "workers":[{"id":1,"session":"cafebabe-0000","label":"POST /chat","state":"busy","busy_ms":61000}]}"#,
    );
    let holders = holders::holders_from(&body);
    assert_eq!(holders.len(), 1, "the legacy array is read: {holders:?}");
    assert_eq!(holders[0].session, "cafebabe-0000");
}

/// 4. `current` is a holder on its own when the thread array does not name it - the shape an older node answers.
#[test]
fn current_is_a_holder_once() {
    let body = health(
        r#"{"ok":true,"queue":0,"node_threads":[],
             "current":{"label":"POST /chat","ms":2000,"session":"11112222-3333"}}"#,
    );
    let holders = holders::holders_from(&body);
    assert_eq!(holders.len(), 1, "one holder: {holders:?}");
    assert_eq!(holders[0].session, "11112222-3333");
    assert_eq!(holders[0].ms, 2000);
}

/// 5. The lines an operator reads: the session as `wa sessions` prints it, what it is doing, how long, and whether
/// it has paused for the waiting deploy. A holder that names no session says so instead of looking truncated.
#[test]
fn holder_lines_name_the_session_and_its_duration() {
    let holders = vec![
        holders::Holder { session: "8082b42e-1111-2222".into(), label: "POST /chat".into(), ms: 134_000, queued: false, completion: false, expired: false, paused: false },
        holders::Holder { session: "deadbeef-1111-2222".into(), label: "POST /chat".into(), ms: 9_000, queued: false, completion: false, expired: false, paused: false },
        holders::Holder { session: "".into(), label: "2 subagent(s) running, 0 queued".into(), ms: 0, queued: false, completion: false, expired: false, paused: false },
    ];
    let lines = holders::holder_lines(&holders, |session| session.starts_with("8082b42e"));
    assert_eq!(lines.len(), 3, "one line per holder: {lines:?}");
    assert_eq!(lines[0], "  busy     session 8082b42e  POST /chat 2m  paused for the deploy", "{lines:?}");
    assert_eq!(lines[1], "  busy     session deadbeef  POST /chat 9s  working", "{lines:?}");
    assert!(lines[2].contains("(no session named)"), "a holder with no session says so: {}", lines[2]);
}

/// 6. The bound is a wall on WAITING, never a licence to kill a turn: it passes over holders that recorded a pause
/// for this request and over nothing else - not a working session, not a subagent, not a run with no session.
#[test]
fn the_bound_passes_over_paused_sessions_only() {
    let working = holders::Holder { session: "8082b42e-1111".into(), label: "POST /chat".into(), ms: 120_000, queued: false, completion: false, expired: false, paused: false };
    let paused_one = holders::Holder { session: "aaaa1111-2222".into(), label: "POST /chat".into(), ms: 120_000, queued: false, completion: false, expired: false, paused: false };
    let nameless = holders::Holder { session: "".into(), label: "2 subagent(s) running, 0 queued".into(), ms: 0, queued: false, completion: false, expired: false, paused: false };

    // Before the bound: held, whatever the holders are doing.
    let early = holders::bound_verdict(10, 180, &[paused_one.clone()], |_| true);
    assert!(matches!(early, holders::Verdict::Wait(_)), "a bound not reached passes over nothing: {early:?}");

    // Everyone paused: the wait is about the node, not about the sessions.
    assert_eq!(holders::bound_verdict(200, 180, &[paused_one.clone()], |_| true), holders::Verdict::Proceed);

    // One session still working, and the snapshot NAMES it: the failure names it too.
    let refused = holders::bound_verdict(200, 180, &[paused_one.clone(), working], |session| session != "8082b42e-1111");
    assert_eq!(refused, holders::Verdict::Fail("session 8082b42e is still working (POST /chat)".to_string()),
        "the refusal names the holder that blocks it");

    // A holder with no session: nothing proves it paused - and nothing there can be FAILED either (23/11).
    match holders::bound_verdict(200, 180, &[nameless], |_| true) {
        holders::Verdict::Wait(why) => assert!(why.contains("names no session"), "{why:?}"),
        other => panic!("an unnamed holder must not fail a request: {other:?}"),
    }

    // The node says busy and names nobody: a guess, not a proof, and not a failure.
    match holders::bound_verdict(200, 180, &[], |_| true) {
        holders::Verdict::Wait(why) => assert!(why.contains("names no holder"), "{why:?}"),
        other => panic!("a node that names nobody must not fail a request: {other:?}"),
    }
}

/// 7. A pause record says something about the request it was written for, and nothing about a later one. The record
/// is the file lua/core/deploy_pause.lua writes at the moment a session pauses.
#[test]
fn a_pause_record_counts_only_for_the_request_it_was_written_for() {
    let _lock = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
    let home = std::env::temp_dir().join(format!("wa-holders-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).unwrap();
    let previous = std::env::var_os("WASM_AGENT_HOME");
    std::env::set_var("WASM_AGENT_HOME", &home);

    std::fs::create_dir_all(paused_dir()).unwrap();
    let record = |since: u64| {
        serde_json::json!({"session": "8082b42e-1111", "since": since, "to": "b".repeat(40),
            "source": "request", "request": "1795341684727384607-2971842-00000000000000000000"}).to_string()
    };
    std::fs::write(paused_dir().join("8082b42e-1111.json"), record(2_000)).unwrap();

    assert_eq!(paused_since("8082b42e-1111", 1_000), Some(2_000), "a pause at or after the request counts");
    assert_eq!(paused_since("8082b42e-1111", 3_000), None,
        "a pause recorded before the request was queued says nothing about it");
    assert_eq!(paused_since("not-a-session", 1_000), None, "a session with no record has not paused");
    assert_eq!(paused_since("", 1_000), None, "and no session is not a session");
    std::fs::write(paused_dir().join("undated.json"), "{not json").unwrap();
    assert_eq!(paused_since("undated", 0), None, "an unreadable record is not a pause");

    match previous {
        Some(value) => std::env::set_var("WASM_AGENT_HOME", value),
        None => std::env::remove_var("WASM_AGENT_HOME"),
    }
    let _ = std::fs::remove_dir_all(&home);
}

/// 8. A request with no `queued_at` still has the time it was written: its name carries it. A wait nothing can
/// measure is a wait nothing can bound.
#[test]
fn a_request_takes_its_time_from_its_name_when_it_records_none() {
    let request = serde_json::json!({"verb": "deploy"});
    assert_eq!(
        request_queued_at(&request, "1700000000123456789-4242-00000000000000000000"),
        1_700_000_000,
        "the name is the queue time"
    );
    let dated = serde_json::json!({"verb": "deploy", "queued_at": 1_700_000_500u64});
    assert_eq!(request_queued_at(&dated, "1700000000123456789-4242-0"), 1_700_000_500, "the field wins when it is there");
    // Nothing to measure: "now" is the only answer, and it means "no wait yet", never "waited for ever".
    let now = request_queued_at(&request, "not-a-stamp");
    assert!(now > 1_700_000_000, "an undated request is not old: {now}");
}

/// 9. A queued turn is NAMED (23/11). MEASURED: the deploy for e9a42d20 was held for twenty-five minutes behind
/// `10 turn(s) admitted and not started` - a count, and a count cannot be asked whether it paused. `/health`
/// names the admitted-and-not-started runs under `queue_sessions`; this reads them, keeps the count for the ones
/// a node could not name, and never turns the two into a number that is neither.
#[test]
fn a_queued_turn_is_named_and_the_unnamed_ones_are_still_counted() {
    let body = health(
        r#"{"ok":true,"queue":2,
             "queue_sessions":{"count":2,"named":1,"truncated":false,"entries":[
               {"run_id":41,"session":"9b28c30d-1111-2222-3333-444455556666","node_thread":0,"kind":"run","waited_ms":45000},
               {"run_id":42,"session":"","node_thread":3,"kind":"completion","waited_ms":50}]},
             "node_threads":[],"current":null,
             "subagents":{"queued":0,"running":0,"active":0}}"#,
    );
    let holders = holders::holders_from(&body);
    let named = holders.iter().find(|holder| holder.session.starts_with("9b28c30d")).expect("the queued session is named");
    assert_eq!(named.label, "admitted, not started");
    assert_eq!(named.ms, 45_000, "and how long it has waited");
    assert!(named.queued, "and that nothing of it has run: {holders:?}");
    assert!(holders.iter().any(|holder| holder.label == "1 turn(s) admitted and not started" && !holder.queued),
        "the turn the node could not name is still counted: {holders:?}");
    let lines = holders::holder_lines(&holders, |_| false);
    assert!(lines.iter().any(|line| line.contains("session 9b28c30d  admitted, not started 45s  not started yet")),
        "the line says a queued turn has not started, not that it is working: {lines:?}");
}

/// 10. A turn that has not started is NOT a turn that paused: no pause record can exist for it (a pause is
/// written by a running turn at a step boundary), so the bound must never pass over one - even if a record with
/// that session's name is there.
#[test]
fn the_bound_never_passes_over_a_turn_that_has_not_started() {
    let queued = holders::Holder::admitted("9b28c30d-1111", "admitted, not started", 45_000);
    let refused = holders::bound_verdict(200, 180, &[queued.clone()], |_| true);
    let holders::Verdict::Fail(why) = &refused else { panic!("a named queued turn is a failure, not a wait: {refused:?}") };
    assert!(why.contains("admitted and not started"), "the refusal names the queued turn: {refused:?}");
    assert!(why.contains("session 9b28c30d"), "with the session as `wa sessions` prints it: {refused:?}");
}

/// 12. A RUN THE NODE HAS ALREADY BOUNDED OUT IS NAMED AND DOES NOT HOLD (27/11). MEASURED: a turn admitted behind a
/// busy node held an install for 25 minutes and nothing bounded the TURN, so the deploy could only die at its own
/// bound. The node now publishes `wait_bound_ms` beside the entries, marks a run `expired`, and refuses it by name
/// at the next free thread (`queue_wait_expired`) - so a sentinel that still held on it would fail an install on
/// work that cannot start. This behaviour does not exist on main, which is the reason the row exists.
#[test]
fn an_expired_queued_run_is_named_and_does_not_hold_the_bound() {
    let body = |expired_field: &str, waited: u64| -> serde_json::Value {
        serde_json::from_str(&format!(r#"{{"busy":true,"queue":1,
            "queue_sessions":{{"count":1,"named":1,"wait_bound_ms":120000,"entries":[
              {{"run_id":1,"session":"9b28c30d-1111","node_thread":0,"kind":"run","waited_ms":{waited}{expired_field}}}]}},
            "node_threads":[],"current":null,"subagents":{{"queued":0,"running":0,"active":0}}}}"#)).unwrap()
    };
    // the node says expired: named, and not a hold
    let holders = holders::holders_from(&body(r#","expired":true"#, 130_000));
    let named = holders.iter().find(|holder| holder.session.starts_with("9b28c30d")).expect("still named for the operator");
    assert!(named.queued && named.expired, "named, and marked with the node's own expiry: {holders:?}");
    assert_eq!(holders::bound_verdict(200, 180, &holders, |_| false), holders::Verdict::Proceed,
        "an expired run must not fail a deploy that is past its bound");
    // an older node that does not publish the flag: the bound beside the entries still decides
    let holders = holders::holders_from(&body("", 130_000));
    assert!(holders.iter().any(|holder| holder.expired), "130s against a 120s published bound is expired");
    // inside its bound the same entry still holds, exactly as before
    let holders = holders::holders_from(&body("", 45_000));
    assert!(!holders.iter().any(|holder| holder.expired));
    assert!(matches!(holders::bound_verdict(200, 180, &holders, |_| true), holders::Verdict::Fail(_)),
        "a queued run inside its bound still fails the request by name");
}

/// 11. A request's NAME carries its queue time only when it is a stamp. MEASURED (23/11): this sentinel read
/// `100-deploy.json` as `100` epoch-nanoseconds - "queued for fifty-six years" - so the request was past every
/// bound the moment it arrived. That was invisible while the bound only picked an announcement; now that a
/// request past its bound without a provable pause FAILS, it would fail a request that had just been written.
#[test]
fn a_request_name_that_is_not_a_stamp_is_not_a_time() {
    assert_eq!(stamp_seconds("1700000000123456789-4242-00000000000000000000"), Some(1_700_000_000));
    assert_eq!(stamp_seconds("100-deploy"), None, "a sequence number is not an epoch-nanos stamp");
    assert_eq!(stamp_seconds("not-a-stamp"), None);
    assert_eq!(stamp_seconds(""), None);
    let fresh = request_queued_at(&serde_json::json!({"verb": "deploy"}), "100-deploy");
    assert!(fresh > 1_700_000_000, "a request with no measurable queue time is not fifty-six years old: {fresh}");
}

/// 12. A CHILD COMPLETION NEVER HOLDS THE INSTALL (23/11). MEASURED twice on avell, in both directions:
///
///   * 13:11Z, session 40adee0f: the node PAUSED the worker for the deploy and the deploy then waited for that
///     same session's queued child completion - a mutual wait, and the request failed at its bound;
///   * 14:37Z, three sessions (da212b83, 6bce1698, b7be279e): the completions were admitted and not started, the
///     node refused to start them while the request waited (its admission gate), and the deploy waited 40 minutes
///     for them. Withdrawing the request made them run within 90s.
///
/// So neither "paused" nor "not started" is the test for a completion: it starts after the install, and the
/// install never waits on it. Asserted from the SHAPE the node answers (`queue_sessions`, `kind: completion`),
/// not from a hand-built holder, so the reader and the rule are judged together.
#[test]
fn a_child_completion_never_holds_the_install() {
    let body = health(
        r#"{"ok":true,"queue":2,
             "queue_sessions":{"count":2,"named":2,"truncated":false,"entries":[
               {"run_id":41,"session":"da212b83-1111-2222-3333-444455556666","node_thread":0,"kind":"completion","waited_ms":1500000},
               {"run_id":42,"session":"6bce1698-1111-2222-3333-444455556666","node_thread":1,"kind":"completion","waited_ms":1500000}]},
             "node_threads":[],"current":null,
             "subagents":{"queued":0,"running":0,"active":0}}"#,
    );
    let holders = holders::holders_from(&body);
    assert_eq!(holders.len(), 2, "each completion is named: {holders:?}");
    assert!(holders.iter().all(|holder| holder.completion && holder.queued), "{holders:?}");
    // NOT ONE of them has a pause record, and the request still proceeds: the install cannot hurt a completion.
    assert_eq!(holders::bound_verdict(200, 180, &holders, |_| false), holders::Verdict::Proceed,
        "an admitted child completion never holds the install: {holders:?}");
    let lines = holders::holder_lines(&holders, |_| false);
    assert!(lines.iter().all(|line| line.contains("does not hold the deploy")), "{lines:?}");
    assert!(lines.iter().any(|line| line.contains("session da212b83  child completion, admitted, not started")),
        "the status says what the turn is: {lines:?}");
}

/// 13. A completion the node could not name does not hold the install either, and a NAMED turn does: the
/// difference is the kind the snapshot reports, not the count.
#[test]
fn a_named_turn_and_a_nameless_completion_are_read_differently() {
    let body = health(
        r#"{"ok":true,"queue":2,
             "queue_sessions":{"count":2,"named":1,"truncated":false,"entries":[
               {"run_id":41,"session":"9b28c30d-1111-2222-3333-444455556666","node_thread":0,"kind":"run","waited_ms":45000},
               {"run_id":42,"session":"","node_thread":3,"kind":"completion","waited_ms":50}]},
             "node_threads":[],"current":null,
             "subagents":{"queued":0,"running":0,"active":0}}"#,
    );
    let holders = holders::holders_from(&body);
    let counted = holders.iter().find(|holder| holder.label == "1 turn(s) admitted and not started")
        .expect("the turn the node could not name is still counted");
    assert!(counted.completion, "and the one it named as a completion is not a turn that must run: {counted:?}");
    // The named turn is the blocker, and it is named: that is a failure the operator can act on.
    let verdict = holders::bound_verdict(200, 180, &holders, |_| true);
    assert!(matches!(verdict, holders::Verdict::Fail(ref why) if why.contains("session 9b28c30d")), "{verdict:?}");

    // The same body with a turn the node could not name: unknown is not yes, and it is not a failure.
    let mut unnameable = body.clone();
    unnameable["queue_sessions"]["entries"][1]["kind"] = serde_json::json!("run");
    let holders = holders::holders_from(&unnameable);
    let verdict = holders::bound_verdict(200, 180, &holders, |_| true);
    match verdict {
        holders::Verdict::Wait(why) => assert!(why.contains("names no session"), "{why:?}"),
        other => panic!("a turn the node could not name must never fail a request: {other:?}"),
    }
}

/// 14. THE REPORTER NAMES WHAT IT KNOWS (23/11). MEASURED: the request for 7865a08e failed at its bound with
/// "the node reports itself busy and names no holder" - and `e9a42d20` sat 25 minutes behind a count-only queue.
/// Two shapes the reader used to throw away are holders: a `current` run the snapshot gives no label, and an
/// overdue operation (which `activity_of` counts as busy on its own).
#[test]
fn a_holder_the_reporter_knows_is_named() {
    let unlabelled = health(
        r#"{"ok":true,"queue":0,"node_threads":[],
             "current":{"label":"","ms":42000,"session":"8082b42e-1111-2222-3333-444455556666"},
             "subagents":{"queued":0,"running":0,"active":0}}"#,
    );
    let holders = holders::holders_from(&unlabelled);
    assert_eq!(holders.len(), 1, "a run named only by its session is still a run: {holders:?}");
    assert_eq!(holders[0].session, "8082b42e-1111-2222-3333-444455556666");
    assert_eq!(holders[0].label, "a run, with no label", "and it says it has no label instead of vanishing");

    let overdue = health(
        r#"{"ok":true,"queue":0,"operation_overdue":true,"node_threads":[],"current":null,
             "subagents":{"queued":0,"running":0,"active":0}}"#,
    );
    let holders = holders::holders_from(&overdue);
    assert!(holders.iter().any(|holder| holder.label == "an operation is overdue"),
        "an overdue operation is work the node reported and nobody named: {holders:?}");
    let lines = holders::holder_lines(&holders, |_| false);
    assert!(lines.iter().any(|line| line.contains("(no session named)  an operation is overdue")));
    match holders::bound_verdict(200, 180, &holders, |_| true) {
        holders::Verdict::Wait(why) => assert!(why.contains("an operation is overdue"), "{why:?}"),
        other => panic!("work with no session is never passed over and never failed: {other:?}"),
    }
}

/// 15. A `Wait` HAS NO BOUND, SO IT SAYS SO ONCE (Fable's review, 23/11 ~17:10Z). An unnamed holder is not a
/// failure and the request keeps waiting - but nothing else would ever tell an operator that the same holder has
/// been there for a quarter of an hour. One notice, naming it, once; a DIFFERENT reason starts its own clock; and
/// the record is on disk, so a `once` and a long-running watcher agree about when the fifteen minutes began.
///
/// The clock is an argument (`now`), which is the whole point of the test: no sleep, no race, no live node.
#[test]
fn a_wait_that_never_ends_is_noticed_once() {
    let _lock = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
    let home = std::env::temp_dir().join(format!("wa-held-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).unwrap();
    let previous = std::env::var_os("WASM_AGENT_HOME");
    std::env::set_var("WASM_AGENT_HOME", &home);

    let key = "1700000000000000000-4242-00000000000000000000.json";
    let why = "the node reports itself busy and names no holder";
    let other = "the holder `2 subagent(s) running, 0 queued` names no session, so nothing proves it paused";

    // The first Wait starts the clock and says nothing: the announcement already covered the fact.
    assert_eq!(wait_notice(key, why, 1_000, 900), None, "a wait that just began is no news");
    assert_eq!(waiting_since(key, why, 1_000).0, 1_000, "and the clock is the one it began at");
    // Fourteen minutes later: still silence, and the clock did not move.
    assert_eq!(wait_notice(key, why, 1_000 + 899, 900), None, "one second short of the notice is silence");
    assert_eq!(waiting_since(key, why, 1_000 + 899).0, 1_000, "the clock survives being read");
    // Fifteen minutes: ONE notice, and it names the holder it is waiting on.
    let notice = wait_notice(key, why, 1_000 + 900, 900).expect("fifteen minutes on the same holder is news");
    assert!(notice.contains("still waiting after 900s on the same holder"), "{notice}");
    assert!(notice.contains("names no holder"), "the notice names what it is waiting on: {notice}");
    assert!(notice.contains("notice, not a failure"), "and that the request is not being failed: {notice}");
    // And never again, however long it waits.
    assert_eq!(wait_notice(key, why, 1_000 + 100_000, 900), None, "a notice is made once, not every tick");
    // A DIFFERENT reason is a different wait: the clock starts again and the notice is due again later.
    assert_eq!(wait_notice(key, other, 1_000 + 100_001, 900), None, "a new holder starts its own clock");
    assert_eq!(waiting_since(key, other, 1_000 + 100_001).0, 1_000 + 100_001);
    assert!(wait_notice(key, other, 1_000 + 100_901, 900).is_some(), "and its own notice when it too never resolves");
    // The request stopped waiting: the next wait starts from zero, so a notice is never inherited.
    clear_wait_clock(key);
    assert_eq!(wait_notice(key, why, 1_000 + 200_000, 900), None, "a cleared request inherits no clock");
    // Turned off by the operator: `0` says nothing, ever.
    assert_eq!(wait_notice(key, why, 1_000 + 400_000, 0), None, "WA_DEPLOY_HOLD_NOTICE=0 is silence");

    match previous {
        Some(value) => std::env::set_var("WASM_AGENT_HOME", value),
        None => std::env::remove_var("WASM_AGENT_HOME"),
    }
    let _ = std::fs::remove_dir_all(&home);
}

/// deploy-bound-number (22/11): the held line printed the installer's idle bound (1800 s) while the hold was
/// enforced by `hold_bound_secs` (180 s). The line now carries the bound it is given, and `announce_hold` gives
/// it `hold_bound_secs()` - the number the request loop compares `waited` with.
#[test]
fn the_held_line_prints_the_bound_the_hold_is_enforced_by() {
    let line = crate::hold_line("the node is busy", 180);
    assert!(line.contains("bound 180s"), "{line}");
    assert!(!line.contains("1800"), "{line}");
    let unbounded = crate::hold_line("the node is busy", 0);
    assert!(unbounded.contains("no bound") && !unbounded.contains("bound 0s"), "{unbounded}");
    let source = include_str!("main.rs");
    let announce = source.split("fn announce_hold(").nth(1).expect("announce_hold");
    let body = &announce[..announce.find("\n}\n").expect("its end")];
    assert!(body.contains("hold_line(why, hold_bound_secs())"), "announce_hold prints the enforced bound");
    assert!(!body.contains("deploy_idle_bound_secs"), "and never the installer's idle bound");
}

// ---------------------------------------------------------------------------------------------------------
// THE RUNNING SUBAGENT CHILD (24/11). MEASURED before this: `/health` published `subagents{"running":1}` and
// nothing else about it, so a deploy held behind one child was told `(no session named)  1 subagent(s) running,
// 0 queued for an unrecorded time` - no session, so `paused()` could not be asked about it, and `bound_verdict`
// could only WAIT for ever. `status` named nobody and the request could not be verified or passed over.

/// How long ago (epoch seconds, as `/health` reports `started_at`) a child that started `ms` ago did so.
fn started_ago(ms: u64) -> f64 {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs_f64())
        .unwrap_or(0.0);
    now - (ms as f64 / 1000.0)
}

/// A child the node reports as RUNNING is named by its session, and the line says what it is and for how long.
#[test]
fn a_running_child_is_named_by_its_session() {
    let session = "c41d0000-1111-2222-3333-444455556666";
    let body = serde_json::json!({
        "ok": true, "queue": 0, "current": null, "node_threads": [],
        "subagents": {"queued": 0, "running": 1, "active": 1, "paused": 0},
        "subagents_detail": {"queued": 0, "running": 1, "active": 1, "paused": 0, "tasks": [{
            "subagent_id": "task-1", "session_id": session, "parent_session_id": "parent-1",
            "profile": "explore", "state": "running", "started_at": started_ago(5_000)
        }]}
    });
    let holders = holders::holders_from(&body);
    assert_eq!(holders.len(), 1, "one holder, the child itself - not a count beside it: {holders:?}");
    assert_eq!(holders[0].session, session, "the child is named by the session it writes: {holders:?}");
    assert_eq!(holders[0].label, "subagent explore");
    assert!(!holders[0].paused, "a running child has not paused");
    assert!(holders[0].ms >= 4_000 && holders[0].ms < 60_000, "and since when, from the runtime's own clock: {holders:?}");
    let lines = holders::holder_lines(&holders, |_| false);
    assert!(lines[0].starts_with("  busy     session c41d0000  subagent explore 5s  working"),
        "the line an operator reads: {lines:?}");
    // A running child is work an install would interrupt: past the bound it is NOT passed over, and the refusal
    // names it (the same rule a working turn gets).
    match holders::bound_verdict(200, 180, &holders, |_| false) {
        holders::Verdict::Fail(why) => assert_eq!(why, "session c41d0000 is still working (subagent explore)"),
        other => panic!("a running child must be named, not passed over: {other:?}"),
    }
}

/// A child the RUNTIME reports as `paused` has let go of the node: it is passed over at the bound, exactly as a
/// session that recorded a pause is - and `status` says which kind of holder it is.
#[test]
fn a_child_the_runtime_calls_paused_does_not_hold_the_install() {
    let body = serde_json::json!({
        "ok": true, "queue": 0, "current": null, "node_threads": [],
        "subagents": {"queued": 0, "running": 0, "active": 0, "paused": 1},
        "subagents_detail": {"queued": 0, "running": 0, "active": 0, "paused": 1, "tasks": [{
            "subagent_id": "task-2", "session_id": "c41d0000-9999", "parent_session_id": "parent-1",
            "profile": "explore", "state": "paused", "started_at": started_ago(30_000)
        }]}
    });
    let holders = holders::holders_from(&body);
    assert_eq!(holders.len(), 1, "the paused child is still reported, never hidden: {holders:?}");
    assert!(holders[0].paused);
    let lines = holders::holder_lines(&holders, |_| false);
    assert!(lines[0].ends_with("  paused for the deploy"), "the runtime's own word: {lines:?}");
    assert_eq!(holders::bound_verdict(200, 180, &holders, |_| false), holders::Verdict::Proceed,
        "a child that paused for this install is exactly what the bound may pass over");
}

/// The node's COUNT is the authority on how many children there are; its list decides how many are named. A node
/// that names fewer than it counts still leaves a holder nothing can ask about - so the request keeps waiting
/// (never passed over, never failed): unknown is not yes.
#[test]
fn a_child_the_snapshot_counts_and_does_not_name_is_still_never_passed_over() {
    let body = serde_json::json!({
        "ok": true, "queue": 0, "current": null, "node_threads": [],
        "subagents": {"queued": 0, "running": 2, "active": 2},
        "subagents_detail": {"queued": 0, "running": 2, "active": 2, "tasks": [{
            "subagent_id": "task-3", "session_id": "c41d0000-aaaa", "profile": "explore",
            "state": "paused", "started_at": started_ago(1_000)
        }]}
    });
    let holders = holders::holders_from(&body);
    assert_eq!(holders.len(), 2, "the named one and the remainder: {holders:?}");
    let unnamed = holders.iter().find(|holder| holder.session.is_empty()).expect("the remainder is counted");
    // The node counts a paused child on its own, never inside `running` (wa-capabilities subagents.rs `summary`), so
    // the listed PAUSED child is not one of the two running ones: both are still unnamed (orchestrator's read, 30/11).
    assert_eq!(unnamed.label, "2 subagent(s) running, 0 queued", "a paused child never stands in for a running one: {unnamed:?}");
    match holders::bound_verdict(200, 180, &holders, |_| false) {
        holders::Verdict::Wait(why) => assert!(why.contains("names no session"), "{why:?}"),
        other => panic!("an unnamed child is never passed over: {other:?}"),
    }
}

/// An OLDER node names no children at all: the count-only holder it can prove is still there, exactly as before
/// this change. The new naming is an addition, never a hole for a node that cannot answer it.
#[test]
fn an_older_node_still_reports_its_children_as_one_unnamed_holder() {
    let body = health(r#"{"ok":true,"queue":0,"current":null,"node_threads":[],"subagents":{"queued":1,"running":2,"active":3}}"#);
    let holders = holders::holders_from(&body);
    assert_eq!(holders.len(), 1, "{holders:?}");
    assert!(holders[0].session.is_empty());
    assert_eq!(holders[0].label, "2 subagent(s) running, 1 queued");
    match holders::bound_verdict(200, 180, &holders, |_| true) {
        holders::Verdict::Wait(why) => assert!(why.contains("names no session"), "{why:?}"),
        other => panic!("an unnamed child is never passed over: {other:?}"),
    }
}

/// A NAMED PAUSED child never stands in for an UNNAMED running one (30/11, the orchestrator's read before landing):
/// the counts say one child runs, the list names only the paused one - the running child must still hold.
#[test]
fn a_named_paused_child_does_not_hide_an_unnamed_running_one() {
    let body = serde_json::json!({
        "ok": true, "queue": 0, "current": null, "node_threads": [],
        "subagents": {"queued": 0, "running": 1, "active": 1, "paused": 1},
        "subagents_detail": {"queued": 0, "running": 1, "active": 1, "paused": 1, "tasks": [{
            "subagent_id": "task-3", "session_id": "c41d0000-7777", "parent_session_id": "parent-1",
            "profile": "explore", "state": "paused", "started_at": started_ago(30_000)
        }]}
    });
    let holders = holders::holders_from(&body);
    assert_eq!(holders.len(), 2, "the paused child AND the unnamed running one: {holders:?}");
    assert!(holders.iter().any(|h| h.session.is_empty() && h.label.starts_with("1 subagent(s) running")), "{holders:?}");
    match holders::bound_verdict(200, 180, &holders, |_| true) {
        holders::Verdict::Proceed => panic!("an unnamed running child must never be passed over"),
        _ => {}
    }
}

/// factory-boring item 19 (13/12): "busy ... names no holder" while the requesting session's own operation followed
/// the deploy. Every unsettled operation is a named holder, and the requesting session's operations are not counted.
#[test]
fn item_19_operations_are_named_and_the_requesters_own_are_not_counted() {
    let body: Value = serde_json::from_str(
        r#"{"ok":true,"queue":0,"operation_overdue":false,"node_threads":[],"current":null,"workers":[],
            "execution_schema":1,"subagents":{"queued":0,"running":0,"active":0},
            "operations":[{"operation_id":"op-follow","session":"aaaaaaaa-requester","state":"running","elapsed_ms":90000},
                          {"operation_id":"op-build","session":"bbbbbbbb-other","state":"running","elapsed_ms":5000}]}"#,
    ).unwrap();
    let holders = holders::holders_from(&body);
    assert!(holders.iter().any(|h| h.session == "aaaaaaaa-requester" && h.label == "operation op-follow (running)"), "{holders:?}");
    assert!(holders.iter().any(|h| h.session == "bbbbbbbb-other" && h.label == "operation op-build (running)"), "{holders:?}");
    let named = holders::named(&holders);
    assert!(named.contains("session aaaaaaaa operation op-follow (running)"), "the hold line names the holder: {named}");
    assert!(!named.contains("90"), "and carries no duration (a stable reason): {named}");

    // The requesting session's following operation is not counted; another session's operation still holds.
    let (seen, discounted) = holders::without_requester(&body, "aaaaaaaa-requester");
    assert_eq!(discounted, vec!["op-follow".to_string()]);
    assert_eq!(super::activity_of(&seen), Some(false), "another session's operation still holds the node");
    let left = holders::holders_from(&seen);
    assert!(left.iter().all(|h| h.session != "aaaaaaaa-requester"), "{left:?}");

    // With only the requester's operation in flight, the node is idle for this request - and busy for any other.
    let only_mine: Value = serde_json::from_str(
        r#"{"ok":true,"queue":0,"operation_overdue":false,"node_threads":[],"current":null,"workers":[],
            "execution_schema":1,"subagents":{"queued":0,"running":0,"active":0},
            "operations":[{"operation_id":"op-follow","session":"aaaaaaaa-requester","state":"running","elapsed_ms":90000}]}"#,
    ).unwrap();
    assert_eq!(super::activity_of(&holders::without_requester(&only_mine, "aaaaaaaa-requester").0), Some(true));
    assert_eq!(super::activity_of(&holders::without_requester(&only_mine, "").0), Some(false), "a request with no session discounts nothing");
    assert_eq!(super::activity_of(&holders::without_requester(&only_mine, "cccccccc-someone").0), Some(false));
}
