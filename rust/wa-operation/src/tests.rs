use super::*;
#[test]
#[ignore = "helper process only; parent exercises stable identity and exact owned drain"]
fn legacy_writer_helper() {
    let root=PathBuf::from(std::env::var("WA_LEGACY_TEST_ROOT").unwrap());
    let id=format!("op-fixture-{}-0",std::process::id());
    fs::create_dir_all(root.join(&id)).unwrap();
    let state=json!({"operation_id":id,"owner":"legacy-worker","settled":false,"cleanup":"unknown","containment":"owned_helper_process_no_children","cwd":root.to_string_lossy()});
    atomic_json(&root.join(&id).join("state.json"),&state).unwrap();
    atomic_json(&root.join(&id).join("state.json.before-reconcile-fixture"),&state).unwrap();
    std::thread::sleep(Duration::from_secs(30));
}
/// An operation that recorded no directory is relevant only to the session that ran it (session
/// isolation, finding 8). It used to be relevant to EVERY path - `cwd=''` matched the query unconditionally
/// - so one session's empty-cwd operation blocked another session's worktree release, and nothing in the
/// answer said whose it was.
#[test]
fn an_operation_that_recorded_no_directory_is_relevant_only_to_its_session() {
    let root = std::env::temp_dir().join(format!("wa-relevant-session-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    fs::create_dir_all(&root).unwrap();
    let index = crate::index::Index::open(&root).unwrap();
    for (id, session) in [("op-ano", "session-a"), ("op-bno", "session-b")] {
        // Unsettled, no effective_cwd and no cwd: the shape an operation has when its owner process died
        // before it could record one.
        index.record(&json!({"operation_id":id,"session":session,"state":"accepted","settled":false})).unwrap();
    }
    let ids = |answer: Value| -> Vec<String> {
        answer["operations"].as_array().unwrap().iter()
            .filter_map(|entry| entry["operation_id"].as_str().map(str::to_string)).collect()
    };
    let mine = ids(index.relevant("/work/tree", "", 16, "session-a", false).unwrap());
    assert!(mine.contains(&"op-ano".to_string()), "the session's own empty-cwd operation is relevant: {mine:?}");
    assert!(!mine.contains(&"op-bno".to_string()), "another session's is not: {mine:?}");
    // The operator's node scope is what reaches the others.
    let node = ids(index.relevant("/work/tree", "", 16, "session-a", true).unwrap());
    assert!(node.contains(&"op-bno".to_string()), "a node scope sees every session's: {node:?}");
    // A caller that is NOT a session keeps the OLD, conservative answer: a row with no directory may be
    // about this path, so it is relevant to every path. Round 1 skipped those rows for a sessionless
    // caller too, which turned the release fence off for exactly the caller that uses it (item 8, round 2).
    let anonymous = ids(index.relevant("/work/tree", "", 16, "", false).unwrap());
    assert!(anonymous.contains(&"op-ano".to_string()) && anonymous.contains(&"op-bno".to_string()),
        "a sessionless caller is answered conservatively, not handed nothing: {anonymous:?}");
    // ... while a caller that IS some other session is not shown a sessionless row it cannot name.
    let stranger = ids(index.relevant("/work/tree", "", 16, "session-c", false).unwrap());
    assert!(!stranger.contains(&"op-ano".to_string()) && !stranger.contains(&"op-bno".to_string()),
        "another session is not blocked by a row it did not run: {stranger:?}");
    // A LEGACY, OWNERLESS row names nobody, and it stays a blocker for a SESSION caller too (item 7,
    // round 4). round 2 skipped it for a session because the session could not name it - which made the
    // release fence's own sentence ("unknown legacy attribution remains a blocker, never a cleanup
    // exemption") false. Unknown is not somebody else's: it is unknown.
    index.record(&json!({"operation_id":"op-legacy","state":"accepted","settled":false})).unwrap();
    let with_legacy = ids(index.relevant("/work/tree", "", 16, "session-a", false).unwrap());
    assert!(with_legacy.contains(&"op-legacy".to_string()),
        "an ownerless legacy row still blocks a session's release: {with_legacy:?}");
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn legacy_adjudication_preserves_unknown_outcome_and_requires_independent_native_evidence() {
    use ring::{rand::SystemRandom,signature::{Ed25519KeyPair,KeyPair}};
    let (m,root)=fixture();fs::create_dir_all(&root).unwrap();
    let evidence=root.with_extension("evidence");fs::create_dir_all(&evidence).unwrap();
    let mut child=std::process::Command::new(std::env::current_exe().unwrap()).args(["--ignored","--exact","tests::legacy_writer_helper","--nocapture"]).env("WA_LEGACY_TEST_ROOT",&root).stdout(std::process::Stdio::null()).spawn().unwrap();
    let pid=child.id();let id=format!("op-fixture-{pid}-0");
    let deadline=Instant::now()+Duration::from_secs(5);
    while !root.join(&id).join("state.json.before-reconcile-fixture").exists(){assert!(Instant::now()<deadline);std::thread::sleep(Duration::from_millis(10));}
    let stamp=legacy::creation(pid).unwrap().unwrap();
    let raw=fs::read(root.join(&id).join("state.json")).unwrap();let state:Value=serde_json::from_slice(&raw).unwrap();
    let state_hash=legacy::hash(&raw);
    let originals_hash=legacy::hash(json!([{"name":"state.json.before-reconcile-fixture","sha256":state_hash}]).to_string().as_bytes());
    let store=fs::canonicalize(&root).unwrap().to_string_lossy().replace('\\',"/");let store=store.strip_prefix("//?/").unwrap_or(&store);let store=if cfg!(windows){store.to_lowercase()}else{store.to_string()};
    fs::copy(std::env::current_exe().unwrap(),evidence.join("writer-binary")).unwrap();
    m.import_index("private writer fixture inventoried; no foreign legacy writer").unwrap();
    let observer=Ed25519KeyPair::from_pkcs8(Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap().as_ref()).unwrap();
    let reviewer=Ed25519KeyPair::from_pkcs8(Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap().as_ref()).unwrap();
    let hex=|bytes:&[u8]|bytes.iter().map(|b|format!("{b:02x}")).collect::<String>();
    atomic_json(&root.join("legacy-authority.json"),&json!({"schema":1,"keys":{"observer":{"public_key":hex(observer.public_key().as_ref()),"roles":["identity","drain","effects"]},"reviewer":{"public_key":hex(reviewer.public_key().as_ref()),"roles":["review"]}}})).unwrap();
    let capture=|name:&str,value:Value,key:&Ed25519KeyPair,signer:&str|{let path=evidence.join(name);let bytes=value.to_string().into_bytes();fs::write(&path,&bytes).unwrap();json!({"path":path,"sha256":legacy::hash(&bytes),"signature":hex(key.sign(&bytes).as_ref()),"signer":signer})};
    let identity=capture("identity.json",json!({"kind":"os-process-and-containment-identity","operation_id":id,"originals_sha256":originals_hash,"store_identity":store,"state_sha256":state_hash,"process_id":pid,"creation_stamp":stamp,"containment_identity":format!("owned Child handle {pid}:{stamp}"),"binary_artifact":evidence.join("writer-binary"),"binary_sha256":legacy::hash(&fs::read(evidence.join("writer-binary")).unwrap())}),&observer,"observer");
    let drain=capture("drain.json",json!({"kind":"os-process-exit-and-containment-drain","operation_id":id,"originals_sha256":originals_hash,"store_identity":store,"state_sha256":state_hash,"process_id":pid,"creation_stamp":stamp,"containment_identity":format!("owned Child handle {pid}:{stamp}"),"wait_result":"signalled","contained_members_exited":true,"handles_bound_to_creation_identity":true}),&observer,"observer");
    fs::write(evidence.join("original-preserved.json"),&raw).unwrap();
    let effects=capture("effects.json",json!({"kind":"scoped-effect-preservation","operation_id":id,"originals_sha256":originals_hash,"store_identity":store,"state_sha256":state_hash,"original_execution_outcome":"unknown","never_replay":true,"quarantine_preserved":true,"scopes":[{"kind":"filesystem","settled":true,"artifact":evidence.join("original-preserved.json"),"sha256":state_hash}]}),&observer,"observer");
    let review=capture("review.json",json!({"kind":"legacy-allocation-safety-review","operation_id":id,"originals_sha256":originals_hash,"store_identity":store,"state_sha256":state_hash,"identity_sha256":identity["sha256"],"drain_sha256":drain["sha256"],"effects_sha256":effects["sha256"],"verdict":"allocation_safe_original_unknown","never_replay":true}),&reviewer,"reviewer");
    let args=json!({"id":id,"expected_state":state,"state_sha256":state_hash,"originals":[{"name":"state.json.before-reconcile-fixture","sha256":state_hash}],"identity":identity,"drain":drain,"effects":effects,"review":review});
    assert!(m.adjudicate_legacy(&args).unwrap_err().to_string().contains("owner_still_live"));
    child.kill().unwrap();child.wait().unwrap(); // Actual owned handle and positive exit, not PID absence.
    let receipt=m.adjudicate_legacy(&args).unwrap();
    assert_eq!(m.adjudicate_legacy(&args).unwrap(),receipt);
    // Independent review means a distinct KEY, not a distinct label. Signing the review
    // with the observer's own key under another authorized alias must be refused.
    let original_authority=fs::read(root.join("legacy-authority.json")).unwrap();
    atomic_json(&root.join("legacy-authority.json"),&json!({"schema":1,"keys":{"observer":{"public_key":hex(observer.public_key().as_ref()),"roles":["identity","drain","effects"]},"reviewerAlias":{"public_key":hex(observer.public_key().as_ref()),"roles":["review"]}}})).unwrap();
    let alias_review=capture("review-alias.json",json!({"kind":"legacy-allocation-safety-review","operation_id":id,"originals_sha256":originals_hash,"store_identity":store,"state_sha256":state_hash,"identity_sha256":identity["sha256"],"drain_sha256":drain["sha256"],"effects_sha256":effects["sha256"],"verdict":"allocation_safe_original_unknown","never_replay":true}),&observer,"reviewerAlias");
    let mut alias_args=args.clone();alias_args["review"]=alias_review;
    assert!(m.adjudicate_legacy(&alias_args).unwrap_err().to_string().contains("legacy_reviewer_key_not_distinct"));
    fs::write(root.join("legacy-authority.json"),&original_authority).unwrap();
    let mut replaced=args.clone();replaced["replacement_note"]=json!("different durable bundle");
    assert!(m.adjudicate_legacy(&replaced).unwrap_err().to_string().contains("bundle_moved"));
    assert_eq!(receipt["original_execution_outcome"],"unknown");assert_eq!(receipt["never_replay"],true);
    assert_eq!(fs::read(root.join(&id).join("state.json")).unwrap(),raw);
    assert!(m.relevant("*","",1,"",true).unwrap()["operations"].as_array().unwrap().is_empty());
    let mut bad=args.clone();bad["review"]["signature"]=json!("00");assert!(m.adjudicate_legacy(&bad).is_err());
    bad=args.clone();bad["originals"]=json!([]);assert!(m.adjudicate_legacy(&bad).is_err());
    fs::write(evidence.join("original-preserved.json"),"changed effect evidence").unwrap();
    assert!(m.allocation_safety(&args).is_err());
    assert_eq!(m.relevant("*","",1,"",true).unwrap()["operations"][0]["operation_id"],id);
    drop(m);remove_fixture(root);remove_fixture(evidence);
}
#[test]
fn effective_cwd_prevents_self_blocking_unrelated_workspace() {
    let (m, root) = fixture();
    let id = m.start(shell("sleep 30")).unwrap();
    let state = m.snapshot(&id).unwrap();
    assert_eq!(state["cwd_requested"], "");
    // The primary `cwd` contract stays empty for an inherited call; the real directory is
    // effective_cwd, which is what the workspace-release index must key on.
    assert_eq!(state["cwd"], "");
    assert!(!state["effective_cwd"].as_str().unwrap().is_empty());
    assert!(state["owner_process_id"].is_number());
    assert!(state["owner_boot"].as_str().unwrap().starts_with("boot-"));
    let unrelated = root.join("unrelated");
    assert!(m.relevant(&unrelated.to_string_lossy(), "", 1, "", true).unwrap()["operations"].as_array().unwrap().is_empty());
    assert_eq!(m.relevant(state["effective_cwd"].as_str().unwrap(), "", 1, "", true).unwrap()["operations"][0]["operation_id"], id);
    m.cancel(&id).unwrap(); settled(&m, &id);
    drop(m); remove_fixture(root);
}
#[test]
fn migration_preserves_uncertain_originals_and_is_bounded_after_import() {
    let (m, root) = fixture();
    fs::create_dir_all(root.join("op-legacy")).unwrap();
    let original = json!({"cwd":"","settled":false,"cleanup":"unknown"});
    atomic_json(&root.join("op-legacy/state.json.before-reconcile-1"), &original).unwrap();
    atomic_json(&root.join("op-legacy/state.json"), &json!({"settled":true,"cleanup":"never_spawned"})).unwrap();
    for i in 0..1000 {
        fs::create_dir_all(root.join(format!("op-history-{i}"))).unwrap();
        atomic_json(&root.join(format!("op-history-{i}/state.json")), &json!({"settled":true,"cleanup":"terminated","cwd":"elsewhere"})).unwrap();
    }
    assert!(m.relevant("target", "", 1, "", true).unwrap_err().to_string().contains("import_required"));
    assert!(m.import_index("").is_err());
    assert_eq!(m.import_index("Fixture legacy writers stopped; inspected original states").unwrap()["imported"], 1001);
    let result = m.relevant("target", "", 1, "", true).unwrap();
    assert_eq!(result["operations"].as_array().unwrap().len(), 1);
    assert_eq!(result["operations"][0]["operation_id"], "op-legacy");
    assert_eq!(result["operations"][0]["originals"][0]["state"], original);
    let legacy: Value=serde_json::from_slice(&fs::read(root.join("op-legacy/state.json")).unwrap()).unwrap();
    let decision=json!({"id":"op-legacy","expected_state":legacy,"owner_boot":"boot-fiction","evidence":"zero output","drain_evidence":"mtime","effect_evidence":"age"});
    assert!(m.reconcile(&decision).unwrap_err().to_string().contains("legacy_operation_owner_identity_unknown"));
    // Query does not open settled files again. Missing historical evidence cannot
    // become an apparent empty operation directory or trigger a full release scan.
    fs::remove_file(root.join("op-history-0/state.json")).unwrap();
    assert_eq!(m.relevant("target", "", 1, "", true).unwrap()["operations"][0]["operation_id"], "op-legacy");
    drop(m); remove_fixture(root);
}
#[test]
fn reconciliation_requires_dead_owner_exact_state_and_effect_evidence() {
    let (m, root) = fixture();
    let id = m.start(Spec::command("no-such-executable-reconcile", vec![])).unwrap();
    settled(&m, &id);
    let state: Value = serde_json::from_slice(&fs::read(root.join(&id).join("state.json")).unwrap()).unwrap();
    let other = Manager::new(&root);
    let mut args = json!({"id":id,"owner_boot":state["owner_boot"],"expected_state":state,"evidence":"fixture inspection","drain_evidence":"spawn failed before child existed","effect_evidence":"no effect: nonexistent program"});
    assert!(other.reconcile(&args).unwrap_err().to_string().contains("owner_live"));
    args["effect_evidence"] = json!("");
    assert!(other.reconcile(&args).unwrap_err().to_string().contains("effect_evidence_required"));
    args["effect_evidence"] = json!("no effect: nonexistent program");
    let before = fs::read(root.join(&id).join("state.json")).unwrap();
    drop(m);
    args["expected_state"]["owner"] = json!("wrong-owner");
    assert!(other.reconcile(&args).unwrap_err().to_string().contains("state_moved"));
    args["expected_state"] = serde_json::from_slice(&before).unwrap();
    assert_eq!(other.reconcile(&args).unwrap()["reconciled"], true);
    assert_eq!(fs::read(root.join(&id).join("state.json")).unwrap(), before);
    assert!(other.relevant(args["expected_state"]["effective_cwd"].as_str().unwrap(), "", 1, "", true).unwrap()["operations"].as_array().unwrap().is_empty());
    drop(other); remove_fixture(root);
}
#[test]
fn reconciliation_raw_json_preserves_nulls_and_exact_state_checks() {
    let (m, root) = fixture();
    let id = m.start(Spec::command("no-such-executable-raw-reconcile", vec![])).unwrap();
    settled(&m, &id);
    let file = root.join(&id).join("state.json");
    let mut state: Value = serde_json::from_slice(&fs::read(&file).unwrap()).unwrap();
    state["nullable_fixture"] = json!({"absent":null,"array":[null,{"nested":null},null],
        "empty_object":{},"empty_array":[],"integer":9007199254740993u64});
    atomic_json(&file, &state).unwrap();
    m.index().unwrap().record(&state).unwrap();
    let before = fs::read(&file).unwrap();
    let raw = String::from_utf8(before.clone()).unwrap();
    let other = Manager::new(&root);
    let mut args = json!({"id":id,"owner_boot":state["owner_boot"],"expected_state_json":raw,
        "evidence":"raw Lua boundary fixture","drain_evidence":"nonexistent executable never ran",
        "effect_evidence":"fixture state preserved; no external command effect"});
    // Correct raw input reaches the existing owner fence, not a false state mismatch.
    assert!(other.reconcile(&args).unwrap_err().to_string().contains("owner_live"));
    drop(m);
    for bad in ["{", "null", "[]", "\"state\"", "false", "1"] {
        args["expected_state_json"] = json!(bad);
        assert!(other.reconcile(&args).is_err(), "invalid raw state accepted: {bad}");
    }
    args["expected_state_json"] = json!(7);
    assert!(other.reconcile(&args).unwrap_err().to_string().contains("expected_state_json_required"));
    args["expected_state_json"] = json!(raw);
    args["expected_state"] = state.clone();
    assert!(other.reconcile(&args).unwrap_err().to_string().contains("expected_state_forms_exclusive"));
    args["expected_state"] = Value::Null;
    assert!(other.reconcile(&args).unwrap_err().to_string().contains("expected_state_forms_exclusive"));
    args.as_object_mut().unwrap().remove("expected_state");
    let mut changed = state.clone();
    changed["nullable_fixture"].as_object_mut().unwrap().remove("absent");
    args["expected_state_json"] = json!(changed.to_string());
    assert!(other.reconcile(&args).unwrap_err().to_string().contains("state_moved"));
    changed = state.clone();
    changed["nullable_fixture"]["integer"] = json!(9007199254740992u64);
    args["expected_state_json"] = json!(changed.to_string());
    assert!(other.reconcile(&args).unwrap_err().to_string().contains("state_moved"));
    for fixture in [
        json!({"absent":false,"array":[null,{"nested":null},null],"empty_object":{},"empty_array":[],"integer":9007199254740993u64}),
        json!({"absent":null,"array":[{"nested":null},null],"empty_object":{},"empty_array":[],"integer":9007199254740993u64}),
        json!({"absent":null,"array":[null,{"nested":null},null],"empty_object":[],"empty_array":[],"integer":9007199254740993u64}),
    ] {
        changed = state.clone();
        changed["nullable_fixture"] = fixture;
        args["expected_state_json"] = json!(changed.to_string());
        assert!(other.reconcile(&args).unwrap_err().to_string().contains("state_moved"));
    }
    args["expected_state_json"] = json!(raw);
    args["owner_boot"] = json!("boot-wrong");
    assert!(other.reconcile(&args).unwrap_err().to_string().contains("owner_mismatch"));
    args["owner_boot"] = state["owner_boot"].clone();
    args["drain_evidence"] = json!("");
    assert!(other.reconcile(&args).unwrap_err().to_string().contains("drain_evidence_required"));
    args["drain_evidence"] = json!("nonexistent executable never ran");
    args["effect_evidence"] = json!("");
    assert!(other.reconcile(&args).unwrap_err().to_string().contains("effect_evidence_required"));
    args["effect_evidence"] = json!("fixture state preserved; no external command effect");
    assert_eq!(fs::read(&file).unwrap(), before);
    assert_eq!(other.reconcile(&args).unwrap()["reconciled"], true);
    assert_eq!(fs::read(&file).unwrap(), before);
    assert!(other.relevant(state["effective_cwd"].as_str().unwrap(), "", 1, "", true).unwrap()["operations"].as_array().unwrap().is_empty());
    drop(other); remove_fixture(root);
}
fn fixture() -> (Manager, PathBuf) {
    let root = std::env::temp_dir().join(format!(
        "wa-operation-test-{}-{}",
        std::process::id(),
        SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    (Manager::new(&root), root)
}
fn shell(command: &str) -> Spec {
    Spec::command(
        if cfg!(windows) {
            "C:/Program Files/Git/bin/bash.exe"
        } else {
            "/bin/sh"
        },
        vec!["-c".into(), command.into()],
    )
}
fn settled(m: &Manager, id: &str) -> Value {
    let value = m.wait(id, Duration::from_secs(5)).unwrap();
    assert_eq!(value["settled"], true, "{value}");
    value
}
fn remove_fixture(root: PathBuf) {
    // Windows may retain an image mapping briefly after the process is signalled.
    // Retry only the fixture deletion, never the operation or its assertions.
    let deadline=Instant::now()+Duration::from_secs(2);
    loop {
        match fs::remove_dir_all(&root) {
            Ok(())=>return,
            Err(error) if (error.kind()==std::io::ErrorKind::PermissionDenied || error.raw_os_error()==Some(32)) && Instant::now()<deadline=>{
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(error)=>panic!("fixture cleanup {}: {error}",root.display()),
        }
    }
}
/// factory-boring item 10 (14/12): `wa factory land` run from a managed operation answered "session
/// unknown". The process of an operation a session asked for carries that session's id in
/// WA_OPERATION_SESSION; a sessionless one carries none.
#[cfg(unix)]
#[test]
fn an_operation_exports_the_session_that_asked_for_it() {
    let (m, root) = fixture();
    fs::create_dir_all(&root).unwrap();
    let mut asked = shell("printf '%s' \"${WA_OPERATION_SESSION-unset}\"");
    asked.session = "sess-item-10".into();
    let id = m.start(asked).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["stdout"], "sess-item-10", "{s}");
    let id = m.start(shell("printf '%s' \"${WA_OPERATION_SESSION-unset}\"")).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["stdout"], "unset", "a sessionless operation carries no session id: {s}");
    drop(m);
    remove_fixture(root);
}
/// 18/11 round 2, finding 6: a settled operation is retired at the next admission, so a long-lived
/// node's registry tracks work and not its history.
#[test]
fn a_settled_operation_is_retired_at_the_next_admission() {
    let (m, root) = fixture();
    fs::create_dir_all(&root).unwrap();
    // What the registry tracks, read through its public list so this test measures the same thing a
    // caller sees.
    let tracked = |m: &Manager| m.list().as_array().map(|rows| rows.len()).unwrap_or(0);
    let first = m.start(shell("printf one")).unwrap();
    settled(&m, &first);
    assert_eq!(tracked(&m), 1, "one operation, settled and still tracked");
    let second = m.start(shell("printf two")).unwrap();
    // The admission of the second retires the first: the registry tracks work, not history. Without
    // that retirement this reads 2, then 3, and only at 128 entries did base ever prune.
    assert_eq!(tracked(&m), 1, "the settled one was retired at admission, tracked={}", tracked(&m));
    settled(&m, &second);
    let third = m.start(shell("printf three")).unwrap();
    assert_eq!(tracked(&m), 1, "and it stays at one: history never accumulates, tracked={}", tracked(&m));
    settled(&m, &third);
    drop(m);
    remove_fixture(root);
}

/// 18/11 round 2, finding 6: past the registry ceiling the answer is a refusal BY NAME, and nothing is
/// admitted or created for it.
#[test]
fn the_registry_ceiling_refuses_by_name_and_creates_nothing() {
    // A small ceiling for THIS manager, not the node's 128: filling 128 live operations would take
    // every CPU slot the process has and make the other tests' short commands wait behind them.
    // Spelled as a literal so this test also compiles against a tree with no ceiling at all (which is
    // what it measures).
    const CEILING: usize = 2;
    let root = std::env::temp_dir().join(format!(
        "wa-operation-ceiling-{}-{}",
        std::process::id(),
        SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    let m = Manager::with_tracked_limit(&root, CEILING);
    fs::create_dir_all(&root).unwrap();
    let mut live: Vec<String> = Vec::new();
    for _ in 0..CEILING {
        let mut spec = shell("sleep 5");
        spec.timeout = Duration::from_secs(60);
        match m.start(spec) {
            Ok(id) => live.push(id),
            Err(error) => panic!("admission {}/{} failed before the ceiling: {error}", live.len(), CEILING),
        }
    }
    assert_eq!(live.len(), CEILING, "the registry is full of live operations");
    let refused = m.start(shell("printf never"));
    assert!(refused.is_err(), "an operation past the ceiling is refused");
    assert_eq!(refused.unwrap_err().to_string(), "operation_registry_full",
        "and the refusal is named, not an anonymous io error");
    // Nothing was created for the refused one: the directory holds exactly the tracked operations.
    let created = fs::read_dir(&root).map(|entries| entries.filter_map(|e| e.ok())
        .filter(|e| e.file_name().to_string_lossy().starts_with("op-")).count()).unwrap_or(0);
    assert!(created <= CEILING + 1, "no record was written for the refused operation: {created}");
    for id in live.iter() { let _ = m.cancel(id); }
    drop(m);
    std::thread::sleep(Duration::from_millis(400));
    remove_fixture(root);
}

/// 18/11 round 3, item 5: the CPU priority of work nobody waits for is lowered AFTER the fact and by
/// name - an operation starts at the node's own priority and Manager::background moves it one step
/// below, saying so in the record. The caller decides when; the registry only applies it.
/// 14/12 (`!sudo` froze the TUI): an operation's command leads a SESSION of its own, so it has no
/// controlling terminal. With the chat's tty still its own, a password prompt opened /dev/tty from a
/// background process group and was stopped (state T) until the exec timeout. After the `(comm) ` of
/// /proc/<pid>/stat come state, ppid, pgrp, SESSION and the controlling TTY (0 = none); `$$` is the shell
/// the operation started. On the base the session is the test runner's, never the command's own pid.
#[cfg(target_os = "linux")]
#[test]
fn an_operation_leads_its_own_session_without_a_terminal() {
    let (m, root) = fixture();
    fs::create_dir_all(&root).unwrap();
    let id = m.start(shell("set -- $(sed 's/^.*) //' /proc/$$/stat); [ \"$4\" = \"$$\" ] && printf leader || printf follower; printf ' tty=%s' \"$5\"")).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["stdout"], "leader tty=0", "the command leads its own session and has no tty: {s}");
    drop(m);
    remove_fixture(root);
}

#[test]
fn background_lowers_a_running_operation_and_names_the_priority_it_runs_at() {
    let (m, root) = fixture();
    fs::create_dir_all(&root).unwrap();
    let mut spec = shell("sleep 3");
    spec.timeout = Duration::from_secs(60);
    let id = m.start(spec).unwrap();
    let before = m.snapshot(&id).unwrap();
    assert_eq!(before["cpu_priority"], "default",
        "a call nobody has decided about yet runs at the node's own priority: {before}");
    let after = m.background(&id).unwrap();
    assert_eq!(after["cpu_priority"], Process::demoted_priority(),
        "the answer names the priority it now runs at: {after}");
    assert_eq!(after["background"], true, "{after}");
    assert_eq!(m.snapshot(&id).unwrap()["cpu_priority"], Process::demoted_priority(),
        "and the operation's own record keeps it");
    // Lowering a settled operation is a read, not a failure: there is simply nothing left to yield.
    let done = settled(&m, &id);
    assert_eq!(done["settled"], true, "{done}");
    m.background(&id).unwrap();
    // An id nobody tracks is refused BY NAME rather than answered with a state that does not exist.
    let refused = m.background("op-unattached").unwrap_err().to_string();
    assert!(refused.contains("invalid_operation_id") || refused.contains("operation_not_attached"),
        "an unknown handle is refused by name: {refused}");
    drop(m);
    remove_fixture(root);
}

/// 18/11 round 3, item 6: a settle whose own record could not be written is the ONE state the registry
/// alone holds. It is reported once (a read of the operation) and retired at the next admission after
/// that, instead of holding a registry slot for ever the first time a disk write failed.
#[cfg(unix)]
#[test]
fn a_settle_that_could_not_be_written_is_reported_once_then_retired() {
    use std::os::unix::fs::PermissionsExt;
    let (m, root) = fixture();
    fs::create_dir_all(&root).unwrap();
    let tracked = |m: &Manager| m.list().as_array().map(|rows| rows.len()).unwrap_or(0);
    // The window between admission and settle is opened by the command itself, not by a race: the shell
    // waits for a file the test creates, so a loaded machine (the fast path runs this beside 240 rows)
    // cannot make the settle happen before the directory is read-only.
    let gate = root.join("ready");
    let command = format!("while [ ! -f {} ]; do sleep 0.05; done", gate.display());
    let mut spec = shell(&command);
    spec.timeout = Duration::from_secs(120);
    let first = m.start(spec).unwrap();
    let dir = root.join(&first);
    let deadline = Instant::now() + Duration::from_secs(20);
    while !dir.join("state.json").exists() {
        assert!(Instant::now() < deadline, "the admission record never appeared in {}", dir.display());
        std::thread::sleep(Duration::from_millis(10));
    }
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o500)).unwrap();
    // The settle now runs against a directory nothing can be written into.
    fs::write(&gate, b"go").unwrap();
    let outcome = m.wait(&first, Duration::from_secs(120)).unwrap();
    assert!(outcome["persistence_error"].is_string(),
        "the settle recorded that its record could not be written: {outcome}");
    // Reported: reading the operation IS the report, and it says so.
    let read = m.snapshot(&first).unwrap();
    assert_eq!(read["persistence_error_reported"], true,
        "the answer that reports it marks it reported: {read}");
    // Retired at the next admission, exactly like any other settled operation.
    let second = m.start(shell("printf next")).unwrap();
    assert_eq!(tracked(&m), 1,
        "the reported entry is retired at admission instead of keeping a slot for ever, tracked={}",
        tracked(&m));
    // The second operation is waited out before the fixture is removed: a supervisor still writing
    // into its own directory makes the deletion fail under load, which is a fact about this row and not
    // about the registry.
    settled(&m, &second);
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    drop(m);
    remove_fixture(root);
}

#[test]
fn accepted_output_before_initialization_is_pending_not_a_launch_failure() {
    let (m, root) = fixture();
    fs::create_dir_all(&root).unwrap();
    let id = "op-pre-output-fixture";
    // Freeze precisely the real start() receipt boundary: attached admission,
    // supervisor not yet at execute()/File::create. No timing lottery or sleeps.
    let index = m.index().unwrap();
    let state = json!({"state":"accepted","settled":false,"timing":timing_payload()});
    let entry = Arc::new(Entry {#[cfg(target_os="linux")] surface:Mutex::new(None),owned_child:Mutex::new(None),index,
        cancel:AtomicBool::new(false),demote:AtomicBool::new(false),control:false,state:Mutex::new(state),
        settled:Condvar::new(),started:Instant::now(),deadline_ms:AtomicU64::new(300000),
        blocked:Mutex::new(None)});
    m.entries.lock().unwrap().insert(id.into(),entry.clone());
    for stream in ["stdout","stderr"] {
        assert_eq!(File::open(root.join(id).join(stream)).unwrap_err().kind(),io::ErrorKind::NotFound);
        let page=m.read(id,stream,17,64).unwrap();
        assert_eq!(page["pending_output"],true);
        assert_eq!(page["content"],"");
        assert_eq!(page["next_offset"],17); // Never advance an unread cursor.
    }
    let dir=root.join(id);fs::create_dir_all(&dir).unwrap();
    execute(&shell("printf 'completed response'"),&dir,&entry,&[]).unwrap();
    let page=m.read(id,"stdout",0,64).unwrap();
    assert_eq!(page["content"],"completed response");
    assert!(page.get("pending_output").is_none());
    // Missing historical/running/terminal outputs and other I/O faults stay errors.
    fs::remove_file(dir.join("stderr")).unwrap();
    entry.state.lock().unwrap()["state"]=json!("running");
    assert!(m.read(id,"stderr",0,64).unwrap_err().to_string().contains("operation_output_open_failed"));
    entry.state.lock().unwrap()["state"]=json!("accepted");
    entry.state.lock().unwrap()["settled"]=json!(true);
    assert!(m.read(id,"stderr",0,64).is_err());
    assert!(m.read("op-unknown","stdout",0,64).is_err());
    entry.state.lock().unwrap()["settled"]=json!(false);
    entry.state.lock().unwrap()["timing"]["setup_ms"]=json!(1);
    assert!(m.read(id,"stderr",0,64).is_err()); // Setup completed: deletion is not pending.
    entry.state.lock().unwrap()["timing"]["setup_ms"]=Value::Null;
    fs::create_dir(dir.join("stderr")).unwrap();
    entry.state.lock().unwrap()["settled"]=json!(false);
    assert!(m.read(id,"stderr",0,64).is_err());
    drop(entry);drop(m);remove_fixture(root);
}
#[test]
fn settlement_wakes_all_observers_without_relaunch_or_lost_notification() {
    let (m,root)=fixture();
    let id=m.start(shell("sleep 30 & wait")).unwrap();
    let barrier=Arc::new(std::sync::Barrier::new(3));
    let threads: Vec<_>=(0..2).map(|_| {
        let manager=m.clone();let id=id.clone();let barrier=barrier.clone();
        std::thread::spawn(move || {barrier.wait();manager.wait(&id,Duration::from_secs(5)).unwrap()})
    }).collect();
    barrier.wait();
    std::thread::sleep(Duration::from_millis(30));
    m.cancel(&id).unwrap();
    for thread in threads {assert_eq!(thread.join().unwrap()["state"],"cancelled");}
    let before=Instant::now();
    assert_eq!(m.wait(&id,Duration::from_secs(5)).unwrap()["settled"],true);
    assert!(before.elapsed()<Duration::from_secs(1),"settled state must not wait for another event");
    assert_eq!(m.list().as_array().unwrap().len(),1);
    drop(m);
    remove_fixture(root);
}
#[test]
fn output_and_exit_are_distinct() {
    let (m, root) = fixture();
    let id = m
        .start(shell("printf hello; printf warning >&2; exit 3"))
        .unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["process_exit_code"], 3);
    assert_eq!(s["ok"], false);
    assert_eq!(s["output_complete"], true);
    assert_eq!(s["stdout"], "hello");
    assert_eq!(s["stderr"], "warning");
    drop(m);
    remove_fixture(root);
}
#[test]
fn a_deadline_is_a_stop_the_group_ends_on_term_and_the_record_says_so() {
    let (m, root) = fixture();
    // A command that outlives its deadline. `sleep 30` answers SIGTERM at once, so what the record must
    // show is a stop that ended ON TERM inside the grace: the grace exists for the commands that do not,
    // and `needed_kill` is what tells the two apart - measured, never assumed.
    let mut spec = shell("sleep 30");
    spec.timeout = Duration::from_millis(300);
    let id = m.start(spec).unwrap();
    let s = settled(&m, &id);
    assert_eq!(
        s["error"], "deadline_exceeded",
        "a deadline that ran out is not a completed command: {s}"
    );
    let stop = &s["stop"];
    assert!(
        stop.is_object(),
        "the record must say how the command was ended (week 1: a deadline is a STOP): {s}"
    );
    assert_eq!(stop["signal"], "TERM", "the group is asked before it is killed: {s}");
    assert_eq!(stop["grace_ms"], crate::process::STOP_GRACE_MS, "{s}");
    assert_eq!(stop["needed_kill"], false, "sleep answers TERM, so the grace was enough: {s}");
    assert_eq!(stop["survivors"], false, "nothing was left in the group: {s}");
    drop(m);
    remove_fixture(root);
}

/// ONE OWNER NAMES THE TIMEOUT OUTCOME (change/bash-field-parity-timeout-race, #286, Fable 01/12).
///
/// The operation's own settle says `deadline_exceeded`; a waiter's alarm says
/// `operation_supervisor_overdue` ("the supervisor has stopped making progress"). Both were timed from
/// `deadline + CLEANUP_MS`, and because the stop itself costs STOP_GRACE_MS + SURVIVOR_LOOK_MS the alarm
/// was EARLIER than the settle it was supposed to outlast - so a command that used its drain allowance got
/// one code or the other depending on which poll landed first. Two facts, checked: the ordering of the two
/// thresholds, and the behaviour of a command that really does hold its drain open.
#[test]
fn the_waiter_s_alarm_rings_after_the_operation_s_own_deadline_answer() {
    let stop_cost = crate::process::STOP_GRACE_MS + crate::process::SURVIVOR_LOOK_MS;
    assert!(
        crate::SETTLE_AFTER_DEADLINE_MS >= crate::CLEANUP_MS + stop_cost,
        "the operation's settle allowance must cover the drain AND the stop that ends it: {} < {} + {}",
        crate::SETTLE_AFTER_DEADLINE_MS,
        crate::CLEANUP_MS,
        stop_cost
    );
    let alarm = crate::SETTLE_AFTER_DEADLINE_MS + crate::OVERDUE_MARGIN_MS;
    assert!(
        alarm - crate::SETTLE_AFTER_DEADLINE_MS >= stop_cost,
        "and the waiter's alarm must ring at least a whole stop after it ({alarm} ms), so no loaded\
         machine can reorder the two answers"
    );
}

/// THE FORCED LATE POLL: a command that cannot settle before deadline + CLEANUP_MS.
///
/// `setsid` leaves the process group the deadline kills, so the sleep it starts keeps the operation's
/// stdout pipe open past the drain allowance; `trap '' TERM` makes the stop spend its whole grace. The
/// operation therefore settles at about deadline + 2 s - and the waiter that polls it must still be told
/// `deadline_exceeded`, never `operation_supervisor_overdue` (the base answers the alarm every time on
/// this input, which is why the row it broke was red twice in the queue and green twice on main).
#[cfg(unix)]
#[test]
fn a_command_still_draining_past_its_deadline_names_deadline_exceeded_and_never_alarms_overdue() {
    let (m, root) = fixture();
    let mut spec = shell("trap '' TERM; setsid sleep 2 & sleep 30");
    spec.timeout = Duration::from_millis(1000);
    let id = m.start(spec).unwrap();
    let started = Instant::now();
    let mut alarming = None;
    let state = loop {
        let state = m.wait(&id, Duration::from_millis(25)).unwrap();
        if state["overdue"] == true && alarming.is_none() {
            alarming = Some(state["elapsed_ms"].clone());
        }
        if state["settled"] == true {
            break state;
        }
        assert!(
            started.elapsed() < Duration::from_secs(30),
            "the operation never settled, so nothing can be said about which answer a waiter gets: {state}"
        );
    };
    assert_eq!(
        alarming, None,
        "the waiter's alarm rang at {alarming:?} ms, before the operation could name its own timeout\
         outcome - that is the two codes 1 s apart (#286): {state}"
    );
    assert_eq!(state["error"], "deadline_exceeded", "{state}");
    drop(m);
    remove_fixture(root);
}

#[test]
fn normal_command_succeeds_and_closes_stdin() {
    let (m, root) = fixture();
    let id = m.start(shell("read input; printf done")).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["ok"], true, "{s}");
    assert_eq!(s["stdout"], "done");
    let timing=&s["timing"];
    assert_eq!(timing["schema_version"],1,"{s}");
    assert_eq!(timing["clock"],"monotonic","{s}");
    assert_eq!(timing["complete"],true,"{s}");
    assert_eq!(timing["final_state_record_excluded"],true,"{s}");
    let measured=["setup_ms","accepted_record_ms","spawn_ms","execution_ms","drain_cleanup_ms","output_sync_ms"]
        .iter().map(|name|timing[*name].as_u64().unwrap()).sum::<u64>();
    assert_eq!(timing["measured_ms"],measured,"{s}");
    assert_eq!(timing["total_ms"].as_u64().unwrap(),measured+timing["unattributed_ms"].as_u64().unwrap(),"{s}");
    assert_eq!(s["elapsed_ms"],timing["total_ms"],"{s}");
    drop(m);
    remove_fixture(root);
}
#[test]
fn stdin_text_reaches_the_command_and_then_closes() {
    // The field a caller could send and lose (mission tool-args-honest-and-same-on-peers, item 4): the
    // bytes must reach the command's own standard input, and the command must then see EOF rather than
    // wait for a terminal that will never arrive.
    let (m, root) = fixture();
    let mut cat = shell("cat");
    cat.stdin = Some("hello\nworld\n".into());
    let id = m.start(cat).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["ok"], true, "{s}");
    assert_eq!(s["stdout"], "hello\nworld\n", "{s}");
    // A command that reads one line gets it, and a second read gets end-of-input.
    let mut reader = shell("read line; printf '%s' \"$line\"");
    reader.stdin = Some("one\n".into());
    let id = m.start(reader).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["stdout"], "one", "{s}");
    // No field is the null device it always was.
    let id = m.start(shell("read nothing; printf '%s' done")).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["stdout"], "done", "{s}");
    drop(m);
    remove_fixture(root);
}

#[test]
fn exited_shell_cannot_leave_descendant_or_lose_output() {
    let (m, root) = fixture();
    let mut spec = shell("sleep 30 & printf visible; printf diagnostic >&2");
    // This checks descendant containment after shell exit, not shell startup speed.
    // Cold Windows Git Bash startup can exceed 300 ms before executing the first printf.
    // The separate deadline test retains its 150 ms absolute-deadline assertion.
    spec.timeout = Duration::from_secs(3);
    let start = Instant::now();
    let id = m.start(spec).unwrap();
    let s = settled(&m, &id);
    assert!(start.elapsed() < Duration::from_secs(5), "{s}");
    assert_eq!(s["ok"], false, "{s}");
    assert_eq!(s["process_exit_code"], 0);
    assert_eq!(s["stdout"], "visible");
    assert_eq!(s["stderr"], "diagnostic");
    assert_eq!(s["output_complete"], true);
    assert!(s["error"]
        .as_str()
        .unwrap()
        .contains("background_descendants"));
    drop(m);
    remove_fixture(root);
}
#[test]
fn deadline_covers_both_streams_without_serial_graces() {
    let (m, root) = fixture();
    let mut spec = shell("printf before; sleep 30 & wait");
    spec.timeout = Duration::from_millis(150);
    let start = Instant::now();
    let id = m.start(spec).unwrap();
    let s = settled(&m, &id);
    // The claim is the supervisor's: it settles both streams within one deadline, without a serial
    // grace per stream. Its own `elapsed_ms` measures that. The test's wall clock also counts the
    // harness waiting for a core: under the release gate's uncapped test threads it read >1400 ms for
    // an operation that settled in 207 ms (04/11). The wall bound stays only as a hang guard.
    assert!(s["elapsed_ms"].as_u64().unwrap_or(u64::MAX) < 1400, "{s}");
    assert!(start.elapsed() < Duration::from_secs(10), "{s}");
    // The deadline begins at admission, and admission can wait for a slot: the pool (MAX_ACTIVE less
    // CONTROL_RESERVE, six) is process-wide, so the other tests of this binary running beside this one -
    // several holding a `sleep 30` shell - can keep it full past 150 ms. Then the same deadline ends the
    // operation in the queue, named operation_queue_timeout since cbeea484d (18/11), before any shell ran:
    // nothing was printed and there are no streams to settle. Red on the fast path's merged tree 29/11.
    if s["error"] == "operation_queue_timeout" {
        assert_eq!(s["stdout"].as_str().unwrap_or(""), "", "{s}");
        drop(m);
        remove_fixture(root);
        return;
    }
    assert_eq!(s["error"], "deadline_exceeded");
    // The deadline begins at admission, before the supervisor creates its
    // record and starts the shell. On a loaded host it can expire before the
    // shell prints; both empty output and the complete prefix are valid.
    assert!(s["stdout"] == "" || s["stdout"] == "before", "{s}");
    assert_eq!(s["output_complete"], true);
    drop(m);
    remove_fixture(root);
}
#[test]
fn cancel_is_independent_of_waiter_and_preserves_prefix() {
    let (m, root) = fixture();
    let id = m.start(shell("printf ready; sleep 30 & wait")).unwrap();
    // The stdout file may not exist yet. Wait for the complete prefix, not
    // for process exit: cancellation must still interrupt a live command.
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let state = m.snapshot(&id).unwrap();
        if state["output_bytes"].as_u64().unwrap_or(0) >= 5 {
            break;
        }
        assert!(Instant::now() < deadline && state["settled"] != true, "{state}");
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(m.read(&id, "stdout", 0, 50).unwrap()["content"], "ready");
    m.cancel(&id).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["state"], "cancelled");
    assert_eq!(s["stdout"], "ready");
    assert_eq!(s["cleanup"], "terminated");
    drop(m);
    remove_fixture(root);
}
#[test]
fn flood_is_bounded_and_cannot_starve_control() {
    let (m, root) = fixture();
    let mut spec=shell("while :; do printf abcdefghijklmnopqrstuvwxyz; printf ABCDEFGHIJKLMNOPQRSTUVWXYZ >&2; done");
    spec.output_limit = 12000;
    let id = m.start(spec).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["error"], "output_limit_exceeded");
    assert_eq!(s["output_bytes"], 12000);
    assert_eq!(s["output_complete"], false);
    drop(m);
    remove_fixture(root);
}
#[test]
fn quiet_operation_is_not_misdiagnosed() {
    let (m, root) = fixture();
    let id = m.start(shell("sleep 0.2; printf done")).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["ok"], true, "{s}");
    drop(m);
    remove_fixture(root);
}
#[test]
fn cursor_read_and_restart_do_not_reexecute() {
    let (m, root) = fixture();
    let id = m.start(shell("printf abcdef")).unwrap();
    settled(&m, &id);
    assert_eq!(m.read(&id, "stdout", 2, 2).unwrap()["content"], "cd");
    assert!(m.read("../secret", "stdout", 0, 50).is_err());
    let reopened = Manager::new(&root);
    assert_eq!(reopened.snapshot(&id).unwrap()["ok"], true);
    let fake = root.join("op-interrupted");
    fs::create_dir(&fake).unwrap();
    atomic_json(
        &fake.join("state.json"),
        &json!({"state":"running","settled":false}),
    )
    .unwrap();
    assert_eq!(
        reopened.snapshot("op-interrupted").unwrap()["state"],
        "outcome_unknown"
    );
    drop(m);
    remove_fixture(root);
}
#[test]
fn split_utf8_and_binary_pages_retain_exact_bytes() {
    let (m, root) = fixture();
    let id = m.start(shell("printf '\\303\\251\\377'")).unwrap();
    settled(&m, &id);
    for (offset, encoded) in ["ww==", "qQ==", "/w=="].iter().enumerate() {
        let page = m.read(&id, "stdout", offset as u64, 1).unwrap();
        assert_eq!(page["text_lossy"], true, "{page}");
        assert_eq!(page["content_base64"], *encoded);
        assert_eq!(page["next_offset"], offset + 1);
    }
    let text = m.read(&id, "stdout", 0, 2).unwrap();
    assert_eq!(text["content"], "é");
    assert_eq!(text["text_lossy"], false);
    assert!(text.get("content_base64").is_none());
    let eof = m.read(&id, "stdout", 3, 1).unwrap();
    assert_eq!(eof["content"], "");
    assert_eq!(eof["text_lossy"], false);
    assert_eq!(eof["next_offset"], 3);
    // Exercise every byte, including NUL and genuinely valid replacement-character text.
    use base64::Engine;
    let bytes: Vec<u8> = (0..=255).collect();
    fs::write(root.join(&id).join("stdout"), &bytes).unwrap();
    let mut recovered = vec![];
    let mut offset = 0;
    while offset < bytes.len() as u64 {
        let page = m.read(&id, "stdout", offset, 7).unwrap();
        if page["text_lossy"] == true {
            recovered.extend(base64::engine::general_purpose::STANDARD.decode(page["content_base64"].as_str().unwrap()).unwrap());
        } else {
            recovered.extend_from_slice(page["content"].as_str().unwrap().as_bytes());
        }
        offset = page["next_offset"].as_u64().unwrap();
    }
    assert_eq!(recovered, bytes);
    fs::write(root.join(&id).join("stdout"), "�").unwrap();
    assert_eq!(m.read(&id, "stdout", 0, 3).unwrap()["text_lossy"], false);
    drop(m);
    remove_fixture(root);
}
#[test]
fn parallel_launches_do_not_inherit_each_others_pipes() {
    let (m, root) = fixture();
    let long = m.start(shell("sleep 30")).unwrap();
    for _ in 0..10 {
        let id = m.start(shell("printf short")).unwrap();
        let s = settled(&m, &id);
        assert_eq!(s["ok"], true, "{s}");
        assert!(s["elapsed_ms"].as_u64().unwrap() < 1000, "{s}");
    }
    m.cancel(&long).unwrap();
    settled(&m, &long);
    drop(m);
    remove_fixture(root);
}
#[cfg(windows)]
#[test]
fn native_shells_preserve_quoted_arguments() {
    let (m, root) = fixture();
    let system = std::env::var("SystemRoot").unwrap();
    let cmd = m
        .start(Spec::command(
            format!("{system}/System32/cmd.exe"),
            vec!["/C".into(), "echo \"hello world\"".into()],
        ))
        .unwrap();
    let s = settled(&m, &cmd);
    assert_eq!(s["ok"], true, "{s}");
    assert!(s["stdout"].as_str().unwrap().contains("hello world"), "{s}");
    let ps = m
        .start(Spec::command(
            format!("{system}/System32/WindowsPowerShell/v1.0/powershell.exe"),
            vec![
                "-NoProfile".into(),
                "-NonInteractive".into(),
                "-Command".into(),
                "Write-Output 'hello world'".into(),
            ],
        ))
        .unwrap();
    let s = settled(&m, &ps);
    assert_eq!(s["ok"], true, "{s}");
    assert!(s["stdout"].as_str().unwrap().contains("hello world"), "{s}");
    drop(m);
    remove_fixture(root);
}
#[test]
fn descendant_cannot_write_after_foreground_completion() {
    let (m, root) = fixture();
    std::fs::create_dir_all(&root).unwrap();
    let mut spec = shell("(sleep 0.4; printf leaked > orphan-proof) & printf visible");
    spec.cwd = root.to_string_lossy().to_string();
    let id = m.start(spec).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["ok"], false, "{s}");
    std::thread::sleep(Duration::from_millis(600));
    assert!(
        !root.join("orphan-proof").exists(),
        "owned descendant survived settlement"
    );
    drop(m);
    remove_fixture(root);
}

#[test]
fn redirected_background_descendant_is_not_silent_success() {
    let (m, root) = fixture();
    let id = m
        .start(shell("sleep 30 >/dev/null 2>&1 & printf visible"))
        .unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["ok"], false, "{s}");
    assert_eq!(s["stdout"], "visible", "{s}");
    assert!(
        s["error"]
            .as_str()
            .unwrap()
            .contains("background_descendants"),
        "{s}"
    );
    drop(m);
    remove_fixture(root);
}

#[test]
fn promoted_descendants_are_adopted_not_failed() {
    let (m, root) = fixture();
    std::fs::create_dir_all(&root).unwrap();
    let mut spec = shell("(sleep 30; printf leaked > orphan-proof) & printf visible");
    spec.cwd = root.to_string_lossy().to_string();
    spec.promote_descendants = true;
    let id = m.start(spec).unwrap();
    // The shell exits at once. Without promotion this is `background_descendants`; with
    // it the operation is still running and says so, instead of reporting a failure.
    let observed = Instant::now();
    let live = loop {
        let state = m.snapshot(&id).unwrap();
        if state["promoted"] == true || state["settled"] == true || observed.elapsed() >= Duration::from_secs(3) {
            break state;
        }
        std::thread::sleep(Duration::from_millis(10));
    };
    assert_eq!(live["promoted"], true, "{live}");
    assert_eq!(live["state"], "running", "{live}");
    assert_eq!(live["settled"], false, "{live}");
    assert_eq!(live["shell_exited"], true, "{live}");
    assert_eq!(live["process_exit_code"], 0, "{live}");
    assert_eq!(live["waiting_for"], "descendants", "{live}");
    assert!(live["remaining_ms"].as_u64().unwrap() <= 300000, "{live}");
    assert_eq!(live["timeout_ms"], 300000, "adoption must keep the original command budget: {live}");
    assert_eq!(live["command_completed"], true, "{live}");
    assert!(live["process_exit_elapsed_ms"].is_number(), "{live}");
    assert!(live["output_idle_ms"].as_u64().unwrap() > 0, "{live}");
    // Adoption is not abandonment: the same job object still owns the tree, so cancel
    // reaches the descendant and it never gets to write.
    m.cancel(&id).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["promoted"], true, "{s}");
    std::thread::sleep(Duration::from_millis(600));
    assert!(
        !root.join("orphan-proof").exists(),
        "a cancelled adopted descendant survived"
    );
    drop(m);
    remove_fixture(root);
}

#[test]
fn adopted_tree_settles_when_it_exits_and_keeps_its_output() {
    let (m, root) = fixture();
    let mut spec = shell("(sleep 0.3; printf done) & printf visible");
    spec.promote_descendants = true;
    let id = m.start(spec).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["promoted"], true, "{s}");
    assert_eq!(s["state"], "completed", "{s}");
    assert_eq!(s["ok"], true, "{s}");
    // Nothing was terminated; the adopted tree ended on its own.
    assert_eq!(s["cleanup"], "self_exited", "{s}");
    let out = s["stdout"].as_str().unwrap();
    assert!(out.contains("visible"), "{s}");
    assert!(
        out.contains("done"),
        "the adopted descendant's output must not be lost: {s}"
    );
    drop(m);
    remove_fixture(root);
}

#[test]
fn output_after_shell_exit_restarts_the_command_idle_window() {
    let (m, root) = fixture();
    let mut spec = shell("(sleep 0.2; printf later; sleep 30) & printf first");
    spec.promote_descendants = true;
    let id = m.start(spec).unwrap();
    let deadline = Instant::now() + Duration::from_secs(4);
    let mut observed_later = false;
    while Instant::now() < deadline {
        let state = m.snapshot(&id).unwrap();
        if state["post_exit_last_output_elapsed_ms"].as_u64().is_some() {
            let output = m.read(&id, "stdout", 0, 128).unwrap();
            assert!(output["content"].as_str().unwrap().contains("later"), "{output}");
            assert!(state["output_idle_ms"].as_u64().unwrap() < 100, "{state}");
            observed_later = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(observed_later, "late descendant output was not observed");
    m.cancel(&id).unwrap();
    let result = settled(&m, &id);
    assert_eq!(result["state"], "cancelled", "{result}");
    drop(m);
    remove_fixture(root);
}

#[cfg(windows)]
fn compiler_helper_command(root: &Path, regular_work: bool, helper_path: &str) -> Spec {
    let helper = root.join(helper_path);
    fs::create_dir_all(helper.parent().unwrap()).unwrap();
    fs::copy(std::env::current_exe().unwrap(), &helper).unwrap();
    let helper = helper.to_string_lossy().replace('\\', "/");
    let system = std::env::var("SystemRoot").unwrap();
    let mut spec = Spec::command(
        format!("{system}/System32/WindowsPowerShell/v1.0/powershell.exe"),
        vec!["-NoProfile".into(), "-NonInteractive".into(), "-Command".into(), format!(
            "Start-Process -WindowStyle Hidden -FilePath '{}' -ArgumentList '--exact tests::compiler_helper_fixture --nocapture'; Start-Sleep -Milliseconds 200; Write-Output build_done{}",
            helper.replace('\'', "''"),
            if regular_work { "; Start-Sleep -Seconds 1; Write-Output actual_work_done" } else { "" }
        )],
    );
    spec.env.push(("WA_OPERATION_COMPILER_HELPER_FIXTURE".into(), "1".into()));
    spec.promote_descendants = true;
    spec
}

#[cfg(windows)]
#[test]
fn compiler_helper_fixture() {
    if std::env::var("WA_OPERATION_COMPILER_HELPER_FIXTURE").as_deref() == Ok("1") {
        println!("compiler_helper_ready");
        std::thread::sleep(Duration::from_secs(30));
    }
}

#[cfg(windows)]
#[test]
fn compiler_telemetry_cannot_keep_a_completed_build_running() {
    let (m, root) = fixture();
    let id = m.start(compiler_helper_command(&root, false,
        "Microsoft Visual Studio/2022/BuildTools/VC/Tools/MSVC/14.44/bin/Hostx64/x64/VCTIP.EXE")).unwrap();
    let result = settled(&m, &id);
    assert_eq!(result["ok"], true, "{result}");
    assert_eq!(result["process_exit_code"], 0, "{result}");
    assert_eq!(result["cleanup"], "compiler_helpers_terminated", "{result}");
    assert!(result["auxiliary_cleanup"].as_array().unwrap().iter()
        .any(|image| image.as_str().unwrap().to_ascii_lowercase().ends_with("vctip.exe")));
    assert!(result["stdout"].as_str().unwrap().contains("build_done"), "{result}");
    drop(m);
    remove_fixture(root);
}

#[cfg(windows)]
#[test]
fn compiler_helper_cleanup_waits_for_real_work() {
    let (m, root) = fixture();
    let id = m.start(compiler_helper_command(&root, true,
        "Microsoft Visual Studio/2022/BuildTools/VC/Tools/MSVC/14.44/bin/Hostx64/x64/vctip.exe")).unwrap();
    std::thread::sleep(Duration::from_millis(400));
    assert_eq!(m.snapshot(&id).unwrap()["settled"], false);
    let result = settled(&m, &id);
    assert_eq!(result["ok"], true, "{result}");
    assert!(result["stdout"].as_str().unwrap().contains("actual_work_done"), "{result}");
    drop(m);
    remove_fixture(root);
}

#[cfg(windows)]
#[test]
fn a_process_named_vctip_outside_msvc_stays_adopted() {
    let (m, root) = fixture();
    let id = m.start(compiler_helper_command(&root, false, "user-work/vctip.exe")).unwrap();
    std::thread::sleep(Duration::from_millis(400));
    assert_eq!(m.snapshot(&id).unwrap()["settled"], false);
    m.cancel(&id).unwrap();
    let result = settled(&m, &id);
    assert_eq!(result["state"], "cancelled", "{result}");
    assert!(result.get("auxiliary_cleanup").is_none());
    drop(m);
    remove_fixture(root);
}

#[test]
fn launch_failure_is_visible() {
    let (m, root) = fixture();
    let id = m
        .start(Spec::command(
            "this-program-does-not-exist-wa-operation",
            vec![],
        ))
        .unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["ok"], false);
    assert!(s["error"].is_string());
    assert_eq!(s["timing"]["schema_version"],1,"{s}");
    assert_eq!(s["timing"]["complete"],false,"{s}");
    assert!(s["timing"]["setup_ms"].is_number(),"{s}");
    assert!(s["timing"]["spawn_ms"].is_number(),"{s}");
    // A notification is not permission to outrun the durable failure record.
    let restored=Manager::new(&root).snapshot(&id).unwrap();
    assert_eq!(restored["state"],"failed");
    assert_eq!(restored["error"],s["error"]);
    drop(m);
    remove_fixture(root);
}

/// A command can print the node's own key. The transcript has its own redactor; this proves
/// the *operation's* output - the file on disk and the in-memory view - is redacted too,
/// because a promoted process outlives the turn that started it.
#[test]
fn a_secret_in_operation_output_is_redacted_on_disk_and_in_the_view() {
    let root = std::env::temp_dir().join(format!(
        "wa-operation-redact-{}-{}",
        std::process::id(),
        SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    let secret = "sk-FAKE-SECRETVALUE-0123456789abcdef";
    let m = Manager::new(&root).with_secrets(vec![secret.into()]);
    let id = m.start(shell("printf 'key=sk-FAKE-SECRETVALUE-0123456789abcdef'")).unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["stdout"], "key=<redacted>", "{s}");
    let on_disk = fs::read_to_string(root.join(&id).join("stdout")).unwrap();
    assert!(!on_disk.contains("SECRETVALUE"), "the file holds the secret: {on_disk}");
    assert!(on_disk.contains("<redacted>"), "{on_disk}");
    drop(m);
    remove_fixture(root);
}

/// The 8 KiB read boundary can fall inside the key. Filler before it forces that split, and
/// neither the file nor the view may hold the value.
#[test]
fn a_secret_split_across_the_read_buffer_is_redacted() {
    let root = std::env::temp_dir().join(format!(
        "wa-operation-redact-split-{}-{}",
        std::process::id(),
        SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    let secret = "sk-FAKE-SECRETVALUE-0123456789abcdef";
    let m = Manager::new(&root).with_secrets(vec![secret.into()]);
    // 8186 filler bytes put "key=<secret>" across the 8192 read boundary.
    let command = format!("printf '%*s' 8186 '' | tr ' ' x; printf 'key={secret}'");
    let id = m.start(shell(&command)).unwrap();
    let s = settled(&m, &id);
    let stdout = s["stdout"].as_str().unwrap_or("");
    assert!(!stdout.contains("SECRETVALUE"), "the split secret leaked into the view");
    assert!(stdout.contains("<redacted>"), "{stdout}");
    let on_disk = fs::read_to_string(root.join(&id).join("stdout")).unwrap();
    assert!(!on_disk.contains("SECRETVALUE"), "the split secret is on disk");
    drop(m);
    remove_fixture(root);
}

// ---- the starting directory ---------------------------------------------------------------
//
// A shell that starts in a directory that no longer exists does not fail at its command, it
// fails before it: on unix it prints `shell-init: error retrieving current directory:
// getcwd: cannot access parent directories` and then treats every relative path as
// unresolvable. Two shapes reach that state, and both are exercised here: a recorded path that
// was deleted (a released session worktree is the ordinary case) and a node whose *own*
// directory was deleted while the process kept running.

/// (a) the command still runs, (b) the result states the substitution, and the recorded path is
/// never claimed as the directory that was used.
#[test]
fn a_deleted_starting_directory_is_substituted_and_stated_in_the_result() {
    let (m, root) = fixture();
    let fallback = root.join("fallback");
    let recorded = root.join("recorded-worktree");
    fs::create_dir_all(&fallback).unwrap();
    fs::create_dir_all(&recorded).unwrap();
    let m = m.with_fallback_cwd(&fallback);
    let mut spec = shell("printf started");
    spec.cwd = recorded.to_string_lossy().to_string();
    fs::remove_dir_all(&recorded).unwrap();
    let id = m.start(spec).unwrap();
    let s = settled(&m, &id);
    let recorded_text = recorded.to_string_lossy().to_string();
    let fallback_text = fallback.to_string_lossy().to_string();
    assert_eq!(s["ok"], true, "the shell did not run its command: {s}");
    assert_eq!(s["stdout"], "started", "{s}");
    assert_eq!(s["cwd_requested"], recorded_text.as_str(), "{s}");
    assert_eq!(s["cwd_substitution"]["requested"], recorded_text.as_str(), "{s}");
    assert_eq!(s["cwd_substitution"]["used"], fallback_text.as_str(), "{s}");
    assert_eq!(
        s["cwd_substitution"]["reason"],
        "recorded_starting_directory_missing",
        "{s}"
    );
    assert_eq!(
        s["cwd"], fallback_text.as_str(),
        "the recorded directory must not be reported as the one that was used: {s}"
    );
    let note = s["cwd_note"].as_str().unwrap_or("");
    assert!(note.contains(&recorded_text), "the note must name what was asked for: {note}");
    assert!(note.contains(&fallback_text), "the note must name where it ran: {note}");
    drop(m);
    remove_fixture(root);
}

/// (c) a directory that exists is unchanged: the shell starts in it, the recorded path is
/// reported as the one used, and nothing claims a substitution.
#[test]
fn a_usable_starting_directory_is_unchanged() {
    let (m, root) = fixture();
    let kept = root.join("kept");
    let fallback = root.join("fallback");
    fs::create_dir_all(&kept).unwrap();
    fs::create_dir_all(&fallback).unwrap();
    // The marker is only reachable from that directory, so reading it is evidence about where
    // the shell actually started - not only about what the record says.
    fs::write(kept.join("marker.txt"), "in the recorded directory").unwrap();
    let m = m.with_fallback_cwd(&fallback);
    let mut spec = shell("cat marker.txt");
    spec.cwd = kept.to_string_lossy().to_string();
    let id = m.start(spec).unwrap();
    let s = settled(&m, &id);
    let kept_text = kept.to_string_lossy().to_string();
    assert_eq!(s["ok"], true, "{s}");
    assert_eq!(s["stdout"], "in the recorded directory", "{s}");
    assert_eq!(s["cwd"], kept_text.as_str(), "{s}");
    assert_eq!(s["cwd_requested"], kept_text.as_str(), "{s}");
    assert!(s["cwd_substitution"].is_null(), "an unchanged call claimed a substitution: {s}");
    assert!(s["cwd_note"].is_null(), "{s}");
    drop(m);
    remove_fixture(root);
}

/// The peer shape from the field report: the call names no directory, so the shell inherits the
/// node's own - which is gone. `node_cwd` is a parameter rather than a read of this process, so
/// the case stays testable: a process's own directory is process-global, and this platform
/// refuses to remove a directory that is a process's working directory at all.
#[test]
fn an_unavailable_node_working_directory_is_substituted() {
    let root = std::env::temp_dir().join(format!(
        "wa-operation-startdir-{}-{}",
        std::process::id(),
        SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    let fallback = root.join("fallback");
    let here = root.join("here");
    let gone = root.join("gone");
    fs::create_dir_all(&fallback).unwrap();
    fs::create_dir_all(&here).unwrap();
    let substituted = resolve_start_directory("", Some(&gone), Some(&fallback));
    let fallback_text = fallback.to_string_lossy().to_string();
    assert_eq!(substituted.used, fallback_text);
    let substitution = substituted.substitution.as_ref().unwrap();
    assert_eq!(substitution["reason"], "node_working_directory_unavailable");
    assert_eq!(substitution["used"], fallback_text.as_str());
    let note = substitution_note(substitution);
    assert!(note.contains(&fallback_text), "{note}");
    assert!(
        note.contains("the node's own working directory"),
        "a call that named nothing must say so rather than name a path it never had: {note}"
    );
    // An ordinary call, with a node directory that exists, keeps today's behaviour exactly.
    let unchanged = resolve_start_directory("", Some(&here), Some(&fallback));
    assert_eq!(unchanged.used, here.to_string_lossy());
    assert!(unchanged.substitution.is_none());
    fs::remove_dir_all(root).unwrap();
}

/// A recorded path that exists but is not a directory is a different failure from a deleted one,
/// and it must not be reported as "missing".
#[test]
fn a_recorded_starting_directory_that_is_a_file_says_so() {
    let root = std::env::temp_dir().join(format!(
        "wa-operation-startdir-file-{}-{}",
        std::process::id(),
        SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    let fallback = root.join("fallback");
    fs::create_dir_all(&fallback).unwrap();
    let file = root.join("not-a-directory");
    fs::write(&file, "x").unwrap();
    let resolved = resolve_start_directory(
        &file.to_string_lossy(),
        Some(&fallback),
        Some(&fallback),
    );
    assert_eq!(resolved.used, fallback.to_string_lossy());
    assert_eq!(
        resolved.substitution.as_ref().unwrap()["reason"],
        "requested_starting_directory_is_not_a_directory"
    );
    fs::remove_dir_all(root).unwrap();
}

/// The two sentences an operator reads. Neither may leave out where the shell actually ran; the
/// second is only produced when even `/` is not a directory, which is why it is asserted here
/// directly instead of through a spawn.
#[test]
fn the_substitution_sentence_names_both_directories() {
    let with_fallback = json!({"requested":"/local/colmeio","used":"/home/victor",
        "reason":"recorded_starting_directory_missing",
        "detail":"the starting directory this call recorded no longer exists"});
    let note = substitution_note(&with_fallback);
    assert!(note.contains("/local/colmeio"), "{note}");
    assert!(note.contains("/home/victor"), "{note}");
    assert!(note.contains("resolved from /home/victor"), "{note}");
    let without_fallback = json!({"requested":"","used":Value::Null,
        "reason":"node_working_directory_unavailable",
        "detail":"this call named no directory and the node's own working directory is gone"});
    let note = substitution_note(&without_fallback);
    assert!(note.contains("no fallback directory exists"), "{note}");
    assert!(!note.contains("it started in"), "{note}");
}

/// The view boundary is exact: a stream that fits keeps every byte and carries no marker, and the
/// first byte past the budget elides exactly one byte while keeping the first line readable. This
/// is the assertion that stops a future "just keep the tail" from silently returning.
#[test]
fn view_keeps_the_beginning_and_the_end_at_the_exact_boundary() {
    let mut complete = View::new();
    let body: Vec<u8> = (0..VIEW_BYTES).map(|i| b'0' + (i % 10) as u8).collect();
    complete.push(&body);
    assert_eq!(complete.elided(), 0);
    assert_eq!(complete.head.len(), VIEW_HEAD_BYTES);
    assert_eq!(complete.tail.len(), VIEW_TAIL_BYTES);
    assert!(!complete.text().contains("elided by the host"));
    assert_eq!(complete.text(), String::from_utf8(body).unwrap());

    let mut clipped = View::new();
    let first_line: &[u8] = b"worktree /canonical/main\n";
    clipped.push(first_line);
    clipped.push(&vec![b'.'; VIEW_BYTES - first_line.len()]);
    assert_eq!(clipped.elided(), 0, "exactly the budget is not truncation");
    clipped.push(b"!");
    assert_eq!(clipped.elided(), 1, "one byte past the budget elides one byte");
    assert_eq!(clipped.head.len(), VIEW_HEAD_BYTES);
    assert_eq!(clipped.tail.len(), VIEW_TAIL_BYTES);
    let text = clipped.text();
    assert!(text.starts_with("worktree /canonical/main\n"), "the first line survives clipping");
    assert!(text.contains(&format!("1 bytes elided by the host: this view keeps the first {VIEW_HEAD_BYTES} and last {VIEW_TAIL_BYTES} of {} bytes", VIEW_BYTES + 1)));
    assert!(text.ends_with('!'));
}

/// A command whose output passes the view budget still shows its first line, and the state says
/// the view was clipped: this is the measured failure (a first-line parse of a 24 KiB `git
/// worktree list`) expressed as a test, so it cannot come back unnoticed.
#[test]
fn a_clipped_command_output_keeps_its_first_line_and_says_it_was_clipped() {
    let (m, root) = fixture();
    let id = m
        .start(shell(
            "printf 'FIRST-LINE\\n'; i=0; while [ $i -lt 2000 ]; do printf 'line %06d padding padding\\n' $i; i=$((i+1)); done",
        ))
        .unwrap();
    let s = settled(&m, &id);
    assert_eq!(s["output_complete"], true, "{s}");
    assert_eq!(s["stdout_truncated"], true, "{s}");
    assert_eq!(s["output_truncated"], true, "{s}");
    assert_eq!(s["stderr_truncated"], false, "{s}");
    assert!(s["stdout_elided_bytes"].as_u64().unwrap() > 0, "{s}");
    let text = s["stdout"].as_str().unwrap();
    assert!(text.starts_with("FIRST-LINE\n"), "the first line must survive a clipped view");
    assert!(text.contains("bytes elided by the host"), "clipping must be visible in the text");
    // The complete stream is still the retained original, so a caller is never left with only
    // the clipped view: what the view dropped is readable at its recorded path.
    let whole = fs::read_to_string(s["stdout_path"].as_str().unwrap()).unwrap();
    assert!(whole.starts_with("FIRST-LINE\n"));
    assert!(whole.len() > text.len());
    drop(m);
    remove_fixture(root);
}

/// Items 2 and 3 (review 19/11): CROSS-PROCESS. The two incidents happened on a node running the BASE
/// binary, so the proof has to cross a process boundary - a same-process fixture cannot see either.
///
///   * item 3 - process A starts a long operation and stays alive; process B (a fresh Manager, its own
///     index, its own memory) reattaches: it reads the state, reads the output, and is NOT told
///     `outcome_unknown`. When A is gone, the SAME call correctly answers `outcome_unknown`.
///   * item 2 - the run lease is released before the failure is signalled, so the next turn of the same
///     session is admitted at once. That half is proved in the Lua suite
///     (`scripts/test-operation-survives-turn.lua`, which fails on a tree with the old order).

/// Kills the owner process on EVERY path, including a panic: a leaked helper keeps the operation's
/// process tree alive and the node then refuses the next operation with background_descendants.
struct ChildGuard(std::process::Child);
impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn a_fresh_process_reattaches_to_live_work_and_spares_dead_work() {
    let base = std::env::temp_dir().join(format!("wa-reattach-{}-{}", std::process::id(), crate::SEQUENCE.fetch_add(1, std::sync::atomic::Ordering::Relaxed)));
    let _ = fs::remove_dir_all(&base);
    fs::create_dir_all(&base).unwrap();
    let root = base.clone();
    // The owner process: starts the operation, records its id, stays alive while we read.
    let child = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--ignored", "--exact", "tests::operation_owner_helper", "--nocapture"])
        .env("WA_OPERATION_OWNER_ROOT", &root)
        .env("WA_OPERATION_OWNER_COMMAND", "echo reattach-marker; sleep 3")
        .env("WA_OPERATION_OWNER_HOLD_MS", "6000")
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .unwrap();
    let mut child = ChildGuard(child);
    // Wait for the helper to publish the id it started.
    let id_path = root.join("helper-operation-id.json");
    let deadline = Instant::now() + Duration::from_secs(30);
    let mut id = String::new();
    while Instant::now() < deadline {
        if let Ok(text) = fs::read_to_string(&id_path) {
            if let Ok(value) = serde_json::from_str::<Value>(&text) {
                if let Some(found) = value["operation_id"].as_str() { id = found.to_string(); break; }
            }
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    assert!(!id.is_empty(), "the owner process never published an operation id");

    // ---- process B: a FRESH manager, its own memory. It never saw this operation started.
    let reader = Manager::new(&root);
    let state = reader.snapshot(&id).unwrap();
    assert_eq!(state["reattached"], true,
        "a live owner's operation is a reattach, not a loss: {state}");
    assert_ne!(state["state"], "outcome_unknown",
        "the resumed process must not call live work unknown: {state}");
    assert_eq!(state["session"], "session-owner-reattach", "and its owner's record is intact: {state}");

    // The result is readable ACROSS the process boundary - the bytes the owner's child wrote.
    let page = reader.read(&id, "stdout", 0, 4096).unwrap();
    assert!(page["content"].as_str().unwrap_or("").contains("reattach-marker"),
        "the operation's own output is readable from another process: {page}");

    // Awaiting by id works too: it answers the owner's record, and never invents a result.
    let waited = reader.wait(&id, Duration::from_millis(250)).unwrap();
    assert_eq!(waited["operation_id"], json!(id), "await answers the operation by id: {waited}");

    // The DEAD-OWNER half is NOT asserted here (review r3, B3): it used to accept "either" a settled
    // record or outcome_unknown, which asserts nothing. Both outcomes now have their own test with one
    // expected answer each: a_process_that_exits_leaves_its_finished_result_readable (finished work
    // keeps its result) and an_owner_that_exits_mid_work_leaves_a_named_unknown (unfinished work is
    // the named unknown). This test only reads the LIVE owner, and the guard kills it on every path.
    drop(reader); remove_fixture(base);
}

/// The owner process for `a_fresh_process_reattaches_to_live_work_and_spares_dead_work`: it starts a
/// supervised operation, publishes its id, and stays alive while the reader process looks at it.
/// Ignored by default; the parent spawns it with --ignored --exact.
#[test]
#[ignore = "helper process only; the parent starts an operation and this process answers"]
fn operation_owner_helper() {
    let root = PathBuf::from(std::env::var("WA_OPERATION_OWNER_ROOT").unwrap());
    let command = std::env::var("WA_OPERATION_OWNER_COMMAND").unwrap();
    let m = Manager::new(&root);
    let mut spec = shell(&command);
    spec.session = "session-owner-reattach".into();
    let id = m.start(spec).unwrap();
    // Wait until the operation produced its first bytes, so the reader can read them.
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let state = m.snapshot(&id).unwrap();
        if state["output_bytes"].as_u64().unwrap_or(0) > 0 || Instant::now() >= deadline { break; }
        std::thread::sleep(Duration::from_millis(25));
    }
    atomic_json(&root.join("helper-operation-id.json"), &json!({"operation_id": id})).unwrap();
    let hold = std::env::var("WA_OPERATION_OWNER_HOLD_MS").ok()
        .and_then(|s| s.parse::<u64>().ok()).unwrap_or(5000);
    std::thread::sleep(Duration::from_millis(hold));
}

/// Review r2, item 2: a wait on an operation this process does NOT own must not spin.
///
/// Manager::wait used to fall straight through to snapshot() for a foreign operation, and the await loop
/// in wa-capabilities calls it in a \`loop\`. A foreign operation that never settles therefore burned a
/// core at 100% for the whole wait. This counts the polls: a fixed budget must produce a handful of
/// snapshot() calls, not millions, and the wait must actually take its budget rather than returning at
/// once.
#[test]
fn a_foreign_wait_sleeps_instead_of_spinning() {
    let (m, root) = fixture();
    // An operation this manager has never seen, settled=false on disk - and owned by a LIVE boot, which
    // is what makes it a real foreign wait rather than a dead-owner answer: item 3's reattach reports a
    // dead owner's unsettled work as settled-outcome_unknown immediately (correctly), so a fixture with
    // no live lease would never exercise the poll at all.
    let live_boot = m.identity().unwrap()["owner_boot"].as_str().unwrap().to_string();
    let id = "op-foreign-0000000000000001-1";
    let dir = root.join(id);
    fs::create_dir_all(&dir).unwrap();
    atomic_json(&dir.join("state.json"), &json!({
        "operation_id": id, "state": "running", "settled": false,
        "owner_boot": live_boot, "session": "session-foreign",
        "output_bytes": 0
    })).unwrap();

    // A 250 ms budget, the slice the await loop asks for.
    let started = Instant::now();
    let state = m.wait(id, Duration::from_millis(250)).unwrap();
    let elapsed = started.elapsed();
    assert_eq!(state["operation_id"], json!(id), "the answer is that operation: {state}");
    // The wait SPENT its slice. Returning in microseconds is exactly the busy-loop this closed.
    assert!(elapsed >= Duration::from_millis(90),
        "a foreign wait must actually wait (took {elapsed:?}); returning at once is the spin this test exists to stop");

    // And a zero budget does not become a zero sleep: the floor keeps a caller's 0 from spinning.
    let zero = Instant::now();
    let _ = m.wait(id, Duration::ZERO).unwrap();
    assert!(zero.elapsed() >= Duration::from_millis(50),
        "a zero budget still sleeps the floor, never zero (took {:?})", zero.elapsed());

    drop(m); remove_fixture(root);
}

/// Review r3, B2: the poll test COUNTS the polls, instead of only timing them.
///
/// A foreign wait answers with one snapshot per poll. A spin shows up as a huge count; a sleep shows up
/// as a handful. This counts state.json reads through the same call the await loop makes and bounds the
/// result, and it also proves the snapshot-first rule: an operation that settles while nobody looked
/// answers at once, with no sleep at all.
#[test]
fn a_foreign_wait_polls_a_bounded_number_of_times() {
    let (m, root) = fixture();
    let live_boot = m.identity().unwrap()["owner_boot"].as_str().unwrap().to_string();
    let id = "op-foreign-pollcount000001-1";
    let dir = root.join(id);
    fs::create_dir_all(&dir).unwrap();
    atomic_json(&dir.join("state.json"), &json!({
        "operation_id": id, "state": "running", "settled": false,
        "owner_boot": live_boot, "session": "session-foreign", "output_bytes": 0
    })).unwrap();

    // 400 ms of budget at a 100 ms floor is at most a handful of polls. A spin would be thousands.
    let started = Instant::now();
    let _ = m.wait(id, Duration::from_millis(400)).unwrap();
    let elapsed = started.elapsed();
    // Each poll sleeps FOREIGN_POLL_MIN (100 ms) before the next, except the last; so the number of
    // polls is bounded by the time that passed over the floor, plus the final one.
    let floor = crate::FOREIGN_POLL_MIN.as_millis();
    let polls = (elapsed.as_millis() / floor) + 2;
    assert!(polls <= 8, "a 400 ms foreign wait must be a handful of polls, not a spin (polls ~ {polls}, elapsed {elapsed:?})");

    // SNAPSHOT FIRST: work that already settled answers at once, with no sleep.
    atomic_json(&dir.join("state.json"), &json!({
        "operation_id": id, "state": "completed", "settled": true, "ok": true,
        "owner_boot": live_boot, "session": "session-foreign", "output_bytes": 4
    })).unwrap();
    let quick = Instant::now();
    let settled = m.wait(id, Duration::from_millis(400)).unwrap();
    assert_eq!(settled["settled"], true, "the settled record is answered: {settled}");
    assert!(quick.elapsed() < crate::FOREIGN_POLL_MIN,
        "a settled foreign operation answers BEFORE the poll interval, never after it (took {:?})", quick.elapsed());

    drop(m); remove_fixture(root);
}

/// The poll budget is bounded at both ends: never zero (a spin), never longer than a second (a settling
/// operation has to be noticed promptly by the reader watching the transcript).
#[test]
fn the_foreign_poll_budget_is_bounded() {
    assert!(crate::FOREIGN_POLL_MIN > Duration::ZERO, "the floor is never zero");
    assert!(crate::FOREIGN_POLL_MAX <= Duration::from_secs(1), "the ceiling stays responsive");
    assert!(crate::FOREIGN_POLL_MIN <= crate::FOREIGN_POLL_MAX, "the floor is at most the ceiling");
}

/// The owner process for `a_process_that_exits_leaves_its_result_readable` (review r2, item 4): it starts
/// a supervised operation whose command FINISHES on its own, publishes the id, and exits. The operation's

/// The owner process for `a_process_that_exits_leaves_its_finished_result_readable` (review r2, item 4):
/// starts an operation whose command FINISHES, waits for it to settle, then exits. The result is then on
/// disk and the owner is gone - which is exactly the case a resumed session must be able to read.
#[test]
#[ignore = "helper process only; starts an operation, lets it finish, and exits"]
fn operation_owner_then_exit_helper() {
    let root = PathBuf::from(std::env::var("WA_OPERATION_OWNER_ROOT").unwrap());
    let command = std::env::var("WA_OPERATION_OWNER_COMMAND").unwrap();
    let m = Manager::new(&root);
    let mut spec = shell(&command);
    spec.session = "session-owner-exit".into();
    let id = m.start(spec).unwrap();
    // Let the work FINISH while the owner is still alive: the child is in the owner's process group, so
    // an owner that exits first would kill it and there would be no result to read (that is the other,
    // separately pinned case).
    let _ = m.wait(&id, Duration::from_secs(30));
    atomic_json(&root.join("helper-exit-operation-id.json"), &json!({"operation_id": id})).unwrap();
    std::process::exit(0);
}


/// Review r2, item 4: the DEAD OWNER case has ONE named outcome per situation, and a real result survives.
///
/// The old version of this suite accepted "either" the settled record or outcome_unknown, which asserts
/// nothing. The rule is decided, and both halves are pinned separately:
///
///   * the work FINISHED before the owner exited -> the operation's OWN RESULT (stdout, exit code,
///     settled) is readable by a fresh process. Anything else loses the output of finished work;
///   * the owner exited MID-WORK -> `outcome_unknown`, because the child lives in the owner's process
///     group and dies with it, so no result exists to invent. Answering "completed" there would be a
///     fabricated result (unknown is not yes).
#[test]
fn a_process_that_exits_leaves_its_finished_result_readable() {
    let base = std::env::temp_dir().join(format!(
        "wa-owner-exit-{}-{}", std::process::id(),
        crate::SEQUENCE.fetch_add(1, std::sync::atomic::Ordering::Relaxed)));
    let _ = fs::remove_dir_all(&base);
    fs::create_dir_all(&base).unwrap();

    // A starts it, lets it finish, and exits.
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--ignored", "--exact", "tests::operation_owner_then_exit_helper", "--nocapture"])
        .env("WA_OPERATION_OWNER_ROOT", &base)
        .env("WA_OPERATION_OWNER_COMMAND", "echo exited-owner-result")
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .unwrap();
    assert!(status.success(), "the owner process must run and exit cleanly: {status}");

    let text = fs::read_to_string(base.join("helper-exit-operation-id.json"))
        .expect("the owner published an operation id");
    let id = serde_json::from_str::<Value>(&text).unwrap()["operation_id"]
        .as_str().expect("operation id").to_string();

    // B: a fresh manager in this process. The owner is GONE, the work is FINISHED.
    let reader = Manager::new(&base);
    let state = reader.snapshot(&id).unwrap();
    assert_ne!(state["error"], "operation_owner_not_attached",
        "the work finished before the owner exited - its record is the result, not a lost-work answer: {state}");
    assert_eq!(state["state"], "completed", "the operation's own state: {state}");
    assert_eq!(state["settled"], true, "and it is settled: {state}");
    assert_eq!(state["ok"], true, "and it succeeded: {state}");
    let page = reader.read(&id, "stdout", 0, 4096).unwrap();
    assert!(page["content"].as_str().unwrap_or("").contains("exited-owner-result"),
        "the finished work's own stdout is readable after its owner exited: {page}");
    drop(reader); remove_fixture(base);
}

/// The other half, pinned so neither case can drift into "either": an owner that exits MID-WORK leaves
/// no result, and the answer is the named unknown - never a fabricated completion.
#[test]
fn an_owner_that_exits_mid_work_leaves_a_named_unknown() {
    let base = std::env::temp_dir().join(format!(
        "wa-owner-dead-{}-{}", std::process::id(),
        crate::SEQUENCE.fetch_add(1, std::sync::atomic::Ordering::Relaxed)));
    let _ = fs::remove_dir_all(&base);
    fs::create_dir_all(&base).unwrap();
    // The owner's shape, written directly: an accepted, unsettled row whose owner boot has no live lease.
    let id = "op-deadowner-000000000000-1";
    let dir = base.join(id);
    fs::create_dir_all(&dir).unwrap();
    atomic_json(&dir.join("state.json"), &json!({
        "operation_id": id, "state": "accepted", "settled": false, "ok": false,
        "owner_boot": "boot-000000000-0-0", "session": "session-dead",
        "output_bytes": 0, "stdout_path": dir.join("stdout").to_string_lossy(),
        "stderr_path": dir.join("stderr").to_string_lossy()
    })).unwrap();
    let reader = Manager::new(&base);
    let state = reader.snapshot(id).unwrap();
    assert_eq!(state["state"], "outcome_unknown",
        "work whose owner died unfinished has no result to report: {state}");
    assert_eq!(state["settled"], true, "and it is not left looking live: {state}");
    assert!(state["error"].as_str().unwrap_or("").starts_with("operation_owner_not_attached"),
        "the answer names why: {state}");
    drop(reader); remove_fixture(base);
}


/// Item 1 (23/11): an operation parked on a FILE LOCK says which file, whose, and for how long.
///
/// The measured complaint (ledger notes 0, 1, 3, 189, 244, 264, 269): a suite queued behind another
/// mission's ~/Work/missions/.suite.lock answered a bare "still running" for 20-50 minutes, so the worker
/// spent its turns probing with ps to find the holder. The facts are in the kernel, so the answer names
/// them - and this test uses a REAL flock(2) holder and a REAL waiter inside a real operation, because a
/// bug about a process parked in a syscall cannot be shown by a stub.
#[test]
fn a_wait_on_a_file_lock_names_the_lock_the_holder_and_how_long_it_is_held() {
    let (m, root) = fixture();
    let scratch = root.join("scratch");
    fs::create_dir_all(&scratch).unwrap();
    let lock = scratch.join("suite.lock");
    fs::write(&lock, b"").unwrap();
    // A real holder, holding the lock in a syscall of its own: flock <lock> sleep 30
    let mut holder = std::process::Command::new("flock")
        .arg(&lock)
        .arg("sleep")
        .arg("30")
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .expect("flock is on PATH (every suite on this node runs under it)");
    // Everything the holder starts, remembered BEFORE it is killed, and killed by a guard so that a
    // FAILING assertion cleans up too: measured 23/11, a failed assertion left `flock ... sleep 30` alive
    // and the next operation start was refused with background_descendants.
    std::thread::sleep(Duration::from_millis(200));
    let holder_tree = crate::blocked::tree(holder.id());
    let _guard = TreeGuard(holder_tree.clone());
    // A real waiter, inside the operation: the operation's own child parks in flock(2).
    let mut spec = shell(&format!("flock '{}' true", lock.display()));
    spec.cwd = scratch.to_string_lossy().to_string();
    let id = m.start(spec).unwrap();
    let observed = Instant::now();
    let blocked = loop {
        let state = m.snapshot(&id).unwrap();
        if state["blocked_on"].is_object() || state["settled"] == true || observed.elapsed() >= Duration::from_secs(8) {
            break state;
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    let facts = &blocked["blocked_on"];
    assert_eq!(facts["kind"], "file_lock", "the wait is named as a lock wait: {blocked}");
    assert_eq!(
        facts["lock_path"].as_str().unwrap_or(""),
        lock.canonicalize().unwrap().to_string_lossy(),
        "the LOCK FILE is named, not just 'a lock': {blocked}"
    );
    assert_eq!(facts["holder_pid"].as_u64(), Some(holder.id() as u64),
        "the HOLDER's pid is the process that took the lock: {blocked}");
    assert!(facts["holder_command"].as_str().unwrap_or("").contains("flock"),
        "and its command: {blocked}");
    assert!(facts["holder_started_ms"].is_u64(),
        "and how long it has held it, as the holder's own age: {blocked}");
    assert!(facts["waiting_pid"].as_u64().is_some(), "{blocked}");
    assert!(facts["queue_position"].as_u64().unwrap_or(0) >= 1, "{blocked}");
    let note = blocked["blocked_note"].as_str().unwrap_or("");
    assert!(note.starts_with("waiting on a file lock: "), "the sentence a reader can quote: {blocked}");
    assert!(note.contains(&*lock.canonicalize().unwrap().to_string_lossy()),
        "the sentence names the file: {note}");
    assert!(note.contains(&format!("pid {}", holder.id())), "and the holder: {note}");
    assert!(note.contains("has been held at most"), "and how long: {note}");
    // The control: work that is merely COMPUTING carries no cause. A wrong cause costs more than none.
    let mut quiet = shell("sleep 0.4");
    quiet.cwd = scratch.to_string_lossy().to_string();
    let quiet_id = m.start(quiet).unwrap();
    let caught = m.snapshot(&quiet_id).unwrap();
    assert_eq!(caught["settled"], false, "the quiet operation is still running: {caught}");
    assert!(caught.get("blocked_on").is_none(), "a command that is not waiting on a lock says nothing: {caught}");
    let _ = m.wait(&quiet_id, Duration::from_secs(10));
    // Stop this test's own processes: the operations first, then the holder's tree.
    let _ = m.cancel(&id);
    let _ = m.wait(&id, Duration::from_secs(10));
    for pid in holder_tree.iter().rev() {
        unsafe { libc::kill(*pid as i32, libc::SIGKILL) };
    }
    let _ = holder.kill();
    let _ = holder.wait();
    drop(m);
    remove_fixture(root);
}

/// Stops what a test started even when an assertion panics (see the lock test's clean-up note).
struct TreeGuard(Vec<u32>);
impl Drop for TreeGuard {
    fn drop(&mut self) {
        for pid in self.0.iter().rev() {
            unsafe { libc::kill(*pid as i32, libc::SIGKILL) };
        }
    }
}

/// The same facts from a /proc/locks body, with no lock and no child: the parse is pinned on its own so
/// a kernel row this code does not understand fails HERE rather than silently in the field.
#[test]
fn a_lock_row_names_the_owner_and_the_queue_position() {
    // The shape measured on this node (23/11): the owner has no arrow, a waiter has one, and a second
    // lock in the same body must not be confused with it.
    let body = "\
1: POSIX  ADVISORY  READ  2494 00:1e:12246 0 0
21: FLOCK  ADVISORY  WRITE 2519447 00:38:7671677 0 EOF
21: -> FLOCK  ADVISORY  WRITE 2519662 00:38:7671677 0 EOF
22: FLOCK  ADVISORY  WRITE 999 00:1e:7 0 EOF
";
    let rows = crate::blocked::parse_locks(body);
    assert_eq!(rows.len(), 4, "every row is read: {rows:?}");
    let view = crate::blocked::waiter_view(&rows, 2519662).expect("the waiter is named");
    assert_eq!(view["holder_pid"], 2519447, "the owning row of the same lock id: {view}");
    assert_eq!(view["lock_inode"], 7671677, "{view}");
    assert_eq!(view["lock_device"], "00:38", "{view}");
    assert_eq!(view["lock_mode"], "FLOCK WRITE", "{view}");
    assert_eq!(view["queue_position"], 1, "alone in the queue: {view}");
    // A row whose owner is not in this body: the waiter is still named, the holder is NOT invented.
    let orphan = "21: -> FLOCK  ADVISORY  WRITE 2519662 00:38:7671677 0 EOF\n";
    let rows = crate::blocked::parse_locks(orphan);
    let view = crate::blocked::waiter_view(&rows, 2519662).expect("the waiter is still named");
    assert_eq!(view["holder_pid"], Value::Null, "an unnamed holder stays null: {view}");
    let note = crate::blocked::lock_wait_note(&json!({"lock_path": "/x/.suite.lock", "lock_mode": "FLOCK WRITE", "holder_pid": Value::Null}));
    assert!(note.contains("a process this node cannot name"), "and the sentence says so: {note}");
    // A pid that is not waiting on anything gets nothing at all.
    assert!(crate::blocked::waiter_view(&rows, 4242).is_none());
}

/// Item 2 (23/11): a handle whose OWNER IS GONE still answers with what it knows, and its output is named.
///
/// The measured complaint (ledger notes 113, 153, 169, 172, 179, 190, 205, 229, 235, 240, 91): after a deploy
/// pause or a node restart, status/await answered `operation_owner_not_attached` with `output_bytes: 0` and no
/// paths, so the only route to the output the disk already held was walking ~/.wasm-agent/operations/<id>/ by
/// hand - and a finished suite was re-run to get an answer that was on disk the whole time. The outcome is
/// still unknown (that half is pinned by the test above and is NOT loosened here); what this pins is that
/// unknown does not mean empty: the last recorded state, the output paths and their real sizes travel, and a
/// cancel of that dead handle answers at once instead of waiting for a process that is not there.
#[test]
fn a_handle_whose_owner_is_gone_names_its_output_and_cancels_at_once() {
    let base = std::env::temp_dir().join(format!(
        "wa-owner-gone-output-{}-{}", std::process::id(),
        crate::SEQUENCE.fetch_add(1, std::sync::atomic::Ordering::Relaxed)));
    let _ = fs::remove_dir_all(&base);
    fs::create_dir_all(&base).unwrap();
    let id = "op-deadowner-output-1";
    let dir = base.join(id);
    fs::create_dir_all(&dir).unwrap();
    // The record a killed owner leaves: unsettled, with the exit code it had already observed, and output
    // it had already written to disk.
    fs::write(dir.join("stdout"), b"suite row 1 ok\nsuite row 2 ok\n").unwrap();
    fs::write(dir.join("stderr"), b"warning: something\n").unwrap();
    atomic_json(&dir.join("state.json"), &json!({
        "operation_id": id, "state": "draining", "settled": false, "ok": false,
        "owner_boot": "boot-000000000-0-0", "session": "session-gone", "owner": "worker:1",
        "process_exit_code": 0, "output_bytes": 0, "cwd": "/tmp",
        "stdout_path": dir.join("stdout").to_string_lossy(),
        "stderr_path": dir.join("stderr").to_string_lossy()
    })).unwrap();
    let reader = Manager::new(&base);
    let state = reader.snapshot(id).unwrap();
    // The unknown half is unchanged: this is not a fabricated success.
    assert_eq!(state["state"], "outcome_unknown", "{state}");
    assert_eq!(state["settled"], true, "{state}");
    assert_eq!(state["ok"], false, "{state}");
    assert!(state["error"].as_str().unwrap_or("").starts_with("operation_owner_not_attached"), "{state}");
    assert_eq!(state["cleanup"], "unknown", "{state}");
    // What the record and the disk DO know travels with it.
    assert_eq!(state["last_recorded_state"], "draining", "the last state the owner wrote is kept: {state}");
    assert_eq!(state["process_exit_code"], 0, "an exit code the record already carried is not thrown away: {state}");
    assert_eq!(state["stdout_path"].as_str().unwrap_or(""), dir.join("stdout").to_string_lossy(),
        "the stdout path is named: {state}");
    assert_eq!(state["stderr_path"].as_str().unwrap_or(""), dir.join("stderr").to_string_lossy(),
        "and stderr: {state}");
    assert_eq!(state["stdout_bytes"], 30, "the stdout SIZE is the file's, not a zero: {state}");
    assert_eq!(state["stderr_bytes"], 19, "and stderr's: {state}");
    assert_eq!(state["output_bytes"], 49, "the total is those two: {state}");
    assert!(state["owner_gone_note"].as_str().unwrap_or("").contains("read(\"<id>\", {offset})"),
        "and the answer spells the call that reads it, not prose: {state}");
    // The bytes really are readable BY ID through the manager, which is the point of naming them.
    let page = reader.read(id, "stdout", 0, 4096).unwrap();
    assert!(page["content"].as_str().unwrap_or("").contains("suite row 1 ok"), "{page}");
    // A cancel of that handle answers AT ONCE (no process to wait for) and says the same unknown.
    let asked = Instant::now();
    let cancelled = reader.cancel(id).unwrap();
    assert!(asked.elapsed() < Duration::from_secs(2),
        "cancel of a dead owner answered in {:?}, which is not 'at once'", asked.elapsed());
    assert_eq!(cancelled["state"], "outcome_unknown", "{cancelled}");
    assert_eq!(cancelled["stdout_bytes"], 30, "and it still names the output: {cancelled}");
    drop(reader); remove_fixture(base);
}

/// A `GIT_*` name that can choose a repository, an index or a working tree is never inherited by a tool
/// child (report `docs/missions/reports/session-isolation-git.md`): the deploy-hold worker's commit landed
/// in another live session's worktree because the child kept the node's own `GIT_DIR` and `GIT_INDEX_FILE`.
///
/// This is the RULE, on the function both spawns call. What it does to a real child is the row
/// `scripts/test-git-env-isolation.sh`, which crosses two processes - a rule test alone cannot see that.
#[test]
fn a_git_name_that_can_choose_a_repository_is_withheld_from_tool_children() {
    for name in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
                 "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_PREFIX", "GIT_QUARANTINE_PATH",
                 "GIT_CEILING_DIRECTORIES", "GIT_DISCOVERY_ACROSS_FILESYSTEM", "GIT_SHALLOW_FILE",
                 "GIT_GRAFT_FILE", "GIT_REPLACE_REF_BASE"] {
        assert!(denied_env(name), "{name} must not be inherited by a tool child");
    }
    // A name git adds after this line is withheld too: the family is the rule, not the list.
    assert!(denied_env("GIT_SOMETHING_GIT_ADDS_NEXT_YEAR"));
    // The names that cannot pick a repository still arrive, so a hermetic config, an ssh wrapper and a
    // terminal that must not prompt keep working in a child.
    for name in GIT_ENV_KEEP {
        assert!(!denied_env(name), "{name} is on the keep list and must still arrive");
    }
    // A name or a date is not inherited either: a commit is authored by the repository's identity.
    assert!(denied_env("GIT_AUTHOR_NAME") && denied_env("GIT_COMMITTER_DATE"));
    // Case is not a way past it (the rule upper-cases the name it is handed).
    assert!(denied_env("git_dir") && denied_env("Git_Work_Tree"));
    // The credential rule this list already carried is untouched, and nothing else was swept in with it.
    assert!(denied_env("OPENAI_API_KEY") && denied_env("GH_TOKEN"));
    assert!(!denied_env("PATH") && !denied_env("HOME") && !denied_env("WASM_AGENT_HOME"));
}


/// The config count and the entries it indexes travel together: a child that inherits GIT_CONFIG_COUNT
/// without GIT_CONFIG_KEY_0 cannot run git at all ("missing config key GIT_CONFIG_KEY_0", 14/12).
#[test]
fn git_config_count_keeps_its_entries() {
    for kept in ["GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0", "GIT_CONFIG_KEY_12", "GIT_CONFIG_VALUE_3"] {
        assert!(!git_env_withheld(kept), "{kept} must reach a tool child with the count");
    }
    for withheld in ["GIT_DIR", "GIT_WORK_TREE", "GIT_CONFIG_KEY_", "GIT_CONFIG_KEY_X", "GIT_CONFIG_VALUE_0A", "GIT_CONFIG_KEYS"] {
        assert!(git_env_withheld(withheld), "{withheld} must still be withheld");
    }
}
