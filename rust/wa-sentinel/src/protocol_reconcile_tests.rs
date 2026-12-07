use super::*;

#[test]
fn reservation_settlement_binds_full_effect_generation() {
    let effect=json!({"id":"fixture","expected_sha":"a".repeat(40),"tree":"b".repeat(40),"owner":"owner","parent":"parent",
        "source":"source","script":"source/scripts/deploy.sh","script_sha256":"c".repeat(64),"target_pid":7,"target_created":"generation",
        "watcher_pid":9,"at":123,"phase":"admitted"});
    assert!(same_effect(&effect,&effect));
    let mut verified=effect.clone();verified["phase"]=json!("verified");verified["verified_at"]=json!("2026-10-07T00:00:00Z");
    assert!(same_effect(&verified,&effect));
    for key in ["id","expected_sha","tree","owner","parent","source","script","script_sha256","target_pid","target_created","watcher_pid","at"] {
        let mut changed=effect.clone();changed[key]=json!("other");assert!(!same_effect(&changed,&effect),"{key}");
    }
    assert!(!same_effect(&Value::Null,&effect));
    let mut changed=effect.clone();changed["unknown_field"]=json!(true);assert!(!same_effect(&changed,&effect));
}

#[test]
fn preinstall_capture_requires_exact_early_failure_and_refuses_partial_install() {
    let intent=json!({"reason":"fixture"});let effect=json!({"script":"C:/source/scripts/deploy.sh","at":123});
    let state=json!({"detail":"pid 7, output appended"});
    let header=deploy_capture_header(Path::new("C:/source/scripts/deploy.sh"),"fixture","detached",123);
    let errors="dirname: command not found\ndate: command not found\ndeploy: the tree has  uncommitted change(s); commit or stash them first\n";
    let text=format!("{header}{errors}--- deploy pid 7 exited with exit code: 1 after 0.4s\n");
    assert!(preinstall_capture(&intent,&effect,&state,&text).is_ok());
    for bad in [text.replace("pid 7 exited","pid 8 exited"),text.replace("exit code: 1","exit code: 0"),
        text.replace(errors,&format!("{errors}deploy: installing through upgrade.sh\n")),format!("{text}{text}"),text.replace("dirname: command not found", "unknown error")] {
        assert!(preinstall_capture(&intent,&effect,&state,&bad).is_err(),"{bad}");
    }
}

#[test]
fn embedded_preinstall_requires_pinned_script_failed_result_and_owned_native_exit() {
    let expected="a".repeat(40);
    let intent=json!({"id":"fixture","expected_sha":expected,"owner":"owner","session":"parent","reason":"fixture"});
    let effect=json!({"id":"fixture","expected_sha":expected,"tree":"b".repeat(40),"owner":"owner","parent":"parent",
        "source":"C:/source","script":"C:/source/scripts/deploy.sh","script_sha256":EMBEDDED_PREINSTALL_SCRIPT,
        "target_pid":11,"target_created":1234,"watcher_pid":9,"at":123,"phase":"admitted"});
    let state=json!({"detail":"pid 7, output appended"});
    let result=json!({"ok":false,"request_id":"fixture","expected_sha":expected,"commit":"aaaaaaaa","branch":"main",
        "reason":"fixture","detail":"embedded runtime check failed; not installing it","node_sha256":"","sentinel_sha256":"","watcher_pid":""});
    let exit=json!({"schema":1,"id":"fixture","expected_sha":expected,"effect":effect,"pid":7,"at":124,"elapsed_ms":400,
        "effect_replayed":false,"installation_verified":false,"exit":{"wait_ok":true,"success":false,"code":1}});
    let header=deploy_capture_header(Path::new("C:/source/scripts/deploy.sh"),"fixture","detached",123);
    let text=format!("{header}deploy: building\nstale embedded Lua module\ndeploy: embedded runtime check failed; not installing it\n--- deploy pid 7 exited with exit code: 1 after 0.4s\n");
    assert!(embedded_preinstall_capture(&intent,&effect,&state,&text,&result,&exit).is_ok());
    let rounded=text.replace("0.4s","8.6s");let mut rounded_exit=exit.clone();rounded_exit["elapsed_ms"]=json!(8593);
    assert!(embedded_preinstall_capture(&intent,&effect,&state,&rounded,&result,&rounded_exit).is_ok());
    assert!((8600.0_f64-8593.0).abs()>1.0,"causal prior 1ms rule refuses retained producer output");
    for mismatch in [rounded.replace("8.6s","8.5s"),rounded.replace("8.6s","8.593s"),rounded.replace("8.6s","8.60s")] {
        assert!(embedded_preinstall_capture(&intent,&effect,&state,&mismatch,&result,&rounded_exit).is_err());
    }
    for key in ["ok","request_id","expected_sha","commit","branch","reason","detail","node_sha256","sentinel_sha256","watcher_pid"] {
        let mut bad=result.clone();bad[key]=json!("foreign");assert!(embedded_preinstall_capture(&intent,&effect,&state,&text,&bad,&exit).is_err(),"result {key}");
    }
    for key in ["schema","id","expected_sha","effect","pid","at","elapsed_ms","effect_replayed","installation_verified","exit"] {
        let mut bad=exit.clone();bad[key]=Value::Null;assert!(embedded_preinstall_capture(&intent,&effect,&state,&text,&result,&bad).is_err(),"exit {key}");
    }
    for key in ["wait_ok","success","code"] {let mut bad=exit.clone();bad["exit"][key]=Value::Null;assert!(embedded_preinstall_capture(&intent,&effect,&state,&text,&result,&bad).is_err());}
    let mut foreign=effect.clone();foreign["script_sha256"]=json!("c".repeat(64));
    assert!(embedded_preinstall_capture(&intent,&foreign,&state,&text,&result,&exit).is_err());
    for bad in [format!("{text}{text}"),text.replace("0.4s","0.5s"),text.replace("pid 7 exited","pid 8 exited"),
        text.replace("deploy: building","deploy: installing through upgrade.sh"),text.replace("deploy: building","upgrade: started"),
        text.replace("deploy: building","deploy: the new binary answers on a scratch port"),text.replace("not installing it","unknown outcome")] {
        assert!(embedded_preinstall_capture(&intent,&effect,&state,&bad,&result,&exit).is_err());
    }
}

#[test]
fn reconciliation_inside_turn_refuses_before_touching_runtime_state() {
    let _lock=ENV_LOCK.lock().unwrap_or_else(|e|e.into_inner());
    let original=std::env::var_os("WASM_AGENT_IN_TURN");std::env::set_var("WASM_AGENT_IN_TURN","1");
    assert!(reconcile("fixture","explicit test").unwrap_err().to_string().contains("external_executor"));
    assert!(reconcile_historical("fixture","explicit test").unwrap_err().to_string().contains("external_executor"));
    // 07/12: retirement is by ROLE, not by "inside a turn" - a top-level session retires its own refused deploy, and
    // only a child is turned away (protocol_codemode_tests). Inside a turn it gets past the door to the evidence.
    assert!(!retire_preinstall("fixture","explicit test").unwrap_err().to_string().contains("external_executor"));
    assert!(deploy_bootstrap::execute(&"a".repeat(40),"owner","parent","explicit test").unwrap_err().to_string().contains("external_executor"));
    match original {Some(v)=>std::env::set_var("WASM_AGENT_IN_TURN",v),None=>std::env::remove_var("WASM_AGENT_IN_TURN")}
}
