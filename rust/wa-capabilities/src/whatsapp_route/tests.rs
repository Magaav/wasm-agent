//! The routing module mirrors the contract's op names, its op -> effect table and its download header, because
//! the node has to name an op and read a stream locally. These tests keep the mirrors honest against the
//! component's own crate (`rust/components/wa-whatsapp/index`), and check that what the node forwards is a
//! request the component decodes and validates - the component is the only judge of a request.
//!
//! WHY IT EXISTS. On 28/11 the seam was written with `download` as the only non-read op, and `backfill` -
//! which asks the phone for history and is a NETWORK op - was called read-only. The host sent the call to
//! the index door and `scripts/test-whatsapp-index.lua` failed with `whatsapp_backfill_use_its_own_door`:
//! the row caught it, but only after a build. This test catches it before one.
use super::*;
use wa_whatsapp_index as contract;

#[test]
fn every_op_the_contract_names_is_an_op_here() {
    let theirs: Vec<&str> = contract::Op::ALL.iter().map(|op| op.as_str()).collect();
    let ours: Vec<&str> = Op::ALL.iter().map(|op| op.as_str()).collect();
    assert_eq!(ours, theirs, "the seam and the contract must name the same ops");
}

#[test]
fn every_effect_matches_the_contracts_table() {
    for theirs in contract::Op::ALL {
        let ours = Op::parse(theirs.as_str()).expect("the op exists here (see the test above)");
        let expected = match theirs.effect() {
            contract::Effect::ReadOnly => Effect::ReadOnly,
            contract::Effect::WritesFiles => Effect::WritesFiles,
            contract::Effect::Network => Effect::Network,
        };
        assert_eq!(ours.effect(), expected, "{} is not the effect the contract states", theirs.as_str());
    }
}

#[test]
fn every_op_keeps_its_tool_name() {
    for op in Op::ALL {
        let theirs = contract::Op::parse(op.as_str()).expect("the op exists in the contract");
        assert_eq!(op.tool(), theirs.tool(), "{} is called by another tool in the contract", op.as_str());
    }
}

#[test]
fn the_download_header_is_the_components() {
    assert_eq!(DOWNLOAD_MAGIC, contract::DOWNLOAD_MAGIC, "the stream's magic is the component's");
    let chunk = contract::download_header(42);
    assert_eq!(download_header_job(&chunk), Some(42), "the job id is read back from the component's header");
    assert_eq!(download_header_job(b"not a header at all"), None);
}

#[test]
fn the_nodes_words_keep_the_contracts_shapes() {
    assert_eq!(refusal_text("search", "bad_since", "x"), contract::refusal_text("search", "bad_since", "x"));
    assert_eq!(slow_text("read", 7, "ready"), contract::slow_text("read", 7, "ready"));
    assert_eq!(state_word("ready"), contract::state_word("ready"));
    assert_eq!(state_word("running"), contract::state_word("running"));
    assert_eq!(constant("queue"), serde_json::json!(contract::QUEUE));
    assert_eq!(constant("registry_op"), serde_json::json!(contract::REGISTRY_OP));
    assert_eq!(constant("max_attempts").as_u64(), Some(contract::MAX_ATTEMPTS as u64));
}

#[test]
fn a_permanent_failure_is_read_from_the_components_own_verdict() {
    assert_eq!(permanent_code("permanent:bad_chat the chat is not a JID").as_deref(), Some("bad_chat"));
    assert_eq!(permanent_code("retry:not_connected"), None, "the component said retry");
    assert_eq!(permanent_code(""), None);
}

#[test]
fn what_the_node_forwards_is_a_request_the_component_decodes_and_validates() {
    // A date string is forwarded as written: the component turns it into millis (`time_value`).
    let routed = validate(
        serde_json::json!({"op": "search", "q": "ok", "chat": null, "since": "2026-12-01", "limit": 5}),
        "build-a",
    )
    .expect("a known op is routed");
    assert_eq!(routed.op, Op::Search);
    let decoded = contract::Request::decode(&routed.request).expect("the component decodes what the node sends");
    let checked = decoded.validate().expect("and validates it");
    assert_eq!(checked.q.as_deref(), Some("ok"));
    assert!(checked.since.is_some(), "the date became a time in the component");
    // A time in no known form is the component's refusal, not the node's.
    let bad = validate(serde_json::json!({"op": "search", "since": "tomorrow-ish"}), "b").expect("routed anyway");
    let refused = contract::Request::decode(&bad.request).err().expect("the component refuses it");
    assert_eq!(refused.code, "bad_since");
    // The same request on another build is another job; on the same build, the same job.
    let again = validate(serde_json::json!({"op": "search", "q": "ok", "since": "2026-12-01", "limit": 5}), "build-a").unwrap();
    assert_eq!(again.dedupe, routed.dedupe, "null fields are dropped, so the same question keys the same");
    let other = validate(serde_json::json!({"op": "search", "q": "ok", "since": "2026-12-01", "limit": 5}), "build-b").unwrap();
    assert_ne!(other.dedupe, routed.dedupe);
    // The only refusal the node makes itself: an op no door routes.
    assert_eq!(validate(serde_json::json!({"op": "teleport"}), "b").err().map(|r| r.code), Some("bad_op".to_string()));
}

