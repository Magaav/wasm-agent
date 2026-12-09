use super::*;
#[test]
fn effect_admission_requires_an_enabled_matching_event_wake_definition() {
    let mut job:Value=serde_json::from_str(include_str!("../../../jobs/on-sentinel-return.json")).unwrap();
    assert!(!deploy_protocol::hook_ready(&job));job["enabled"]=json!(true);
    assert!(deploy_protocol::hook_ready(&job));
    for (section,key,value) in [("trigger","kind","schedule"),("trigger","topic","other"),("action","kind","run"),("action","dedupe_key","other")] {
        let mut changed=job.clone();changed[section][key]=json!(value);assert!(!deploy_protocol::hook_ready(&changed));
    }
}
#[test]
fn busy_protocol_ack_is_persistent_but_never_completion() {
    let _lock=ENV_LOCK.lock().unwrap_or_else(|e|e.into_inner());
    let home=std::env::temp_dir().join(format!("wa-protocol-{}",std::process::id()));
    let previous=std::env::var_os("WASM_AGENT_HOME");
    std::env::set_var("WASM_AGENT_HOME",&home);
    let request=json!({"verb":"deploy","id":"private-1","expected_sha":"a".repeat(40),"queued_at":now_epoch(),"session":"parent","prompt":"verify"});
    deploy_protocol::validate(&request,"private-1").unwrap();
    deploy_protocol::intake(&request,"private-1").unwrap();
    let mut changed=request.clone();changed["session"]=json!("victim");
    assert!(deploy_protocol::intake(&changed,"private-1").unwrap_err().to_string().contains("immutable_intent_mismatch"));
    assert!(perform(&request).unwrap_err().to_string().contains("protocol_owner_required"));
    let started=Instant::now();
    deploy_protocol::record(&request,"private-1","accepted","not complete").unwrap();
    deploy_protocol::record(&request,"private-1","held","busy").unwrap();
    assert!(started.elapsed()<Duration::from_secs(5));
    let dir=sentinel_dir().join("deploy-protocol/private-1");
    let ack:Value=serde_json::from_slice(&std::fs::read(dir.join("ack.json")).unwrap()).unwrap();
    assert_eq!(ack["phase"],"held");
    let state:Value=serde_json::from_slice(&std::fs::read(dir.join("state.json")).unwrap()).unwrap();
    assert_eq!(state["phase"],"held");
    assert!(!dir.join("result.json").exists());
    assert!(deploy_protocol::validate(&request,"wrong-id").is_err());
    for field in ["expected_sha","session","verb","owner"] {
        let mut removed=request.clone();removed.as_object_mut().unwrap().remove(field);
        if removed != request { assert!(deploy_protocol::intake(&removed,"private-1").is_err()); }
    }
    for value in [Value::Null,json!(42),json!(false)] {let mut changed=request.clone();changed["expected_sha"]=value;assert!(deploy_protocol::intake(&changed,"private-1").is_err());}
    for value in [Value::Null,json!(42),json!(false),json!({}),json!([])] {
        let malformed=json!({"id":"unreserved","verb":"deploy","expected_sha":value,"session":"parent"});
        assert!(perform(&malformed).unwrap_err().to_string().contains("full 40-character"));
    }
    let mut missing=request.clone();missing.as_object_mut().unwrap().remove("queued_at");
    assert!(deploy_protocol::validate(&missing,"private-1").is_err());
    match previous {Some(v)=>std::env::set_var("WASM_AGENT_HOME",v),None=>std::env::remove_var("WASM_AGENT_HOME")};
    std::fs::remove_dir_all(home).unwrap();
}

#[test]
fn canonical_selection_revalidates_exact_remote_main_without_spawning() {
    let _lock=ENV_LOCK.lock().unwrap_or_else(|e|e.into_inner());
    let home=std::env::temp_dir().join(format!("wa-canonical-{}",std::process::id()));
    std::fs::create_dir_all(home.join("install")).unwrap();
    let root=home.join("repo");std::fs::create_dir_all(root.join("scripts/lib")).unwrap();
    // MOVED 30/11 (Fable's read of d984e5e8b, the commit that made the sentinel run the proven sha's own script): the
    // fixture carries deploy-by-proof (scripts/lib/deploy-target.sh), and the script selected is that sha's copy in its
    // proven pin - never the checkout's own file. The refusals below are unchanged.
    std::fs::write(root.join("scripts/lib/deploy-target.sh"),"# deploy-by-proof fixture\n").unwrap();
    let git=|args:&[&str]| {let out=std::process::Command::new("git").arg("-C").arg(&root).args(args).output().unwrap();assert!(out.status.success(),"{}",String::from_utf8_lossy(&out.stderr));String::from_utf8_lossy(&out.stdout).trim().to_owned()};
    git(&["init","-b","main"]);git(&["config","user.email","fixture@example.invalid"]);git(&["config","user.name","fixture"]);
    std::fs::write(root.join("scripts/deploy.sh"),"never execute fixture selection\n").unwrap();git(&["add","."]);git(&["commit","-m","fixture"]);
    let sha=git(&["rev-parse","HEAD"]);
    git(&["remote","add","origin",root.to_str().unwrap()]);git(&["fetch","origin"]);
    std::fs::write(home.join("install/runtime-worktree.txt"),root.display().to_string()).unwrap();
    let previous=std::env::var_os("WA_INSTALL_DIR");std::env::set_var("WA_INSTALL_DIR",home.join("install"));
    let selected=deploy_protocol::canonical_script(&sha).unwrap();
    assert_ne!(selected,root.join("scripts/deploy.sh"),"the checkout's own copy is never the one selected");
    assert!(selected.to_string_lossy().contains("proven-pins")&&selected.ends_with("scripts/deploy.sh"),"{}",selected.display());
    assert_eq!(std::fs::read_to_string(&selected).unwrap(),"never execute fixture selection\n","the selected script is the sha's own bytes");
    assert!(deploy_protocol::canonical_script(&"b".repeat(40)).is_err());
    std::fs::write(root.join("dirty"),"changed").unwrap();assert!(deploy_protocol::canonical_script(&sha).is_err());
    std::fs::remove_file(root.join("dirty")).unwrap();git(&["checkout","-b","wrong"]);assert!(deploy_protocol::canonical_script(&sha).is_err());
    match previous {Some(v)=>std::env::set_var("WA_INSTALL_DIR",v),None=>std::env::remove_var("WA_INSTALL_DIR")};
    std::fs::remove_dir_all(home).unwrap();
}
#[test]
fn a_refused_installer_settles_its_own_reservation() {
    // Measured 06/12: a deploy refused with `refused(target_not_proven)` left the reservation `admitted` and the
    // next deploy was refused for thirteen hours. The installer's result says it exited before installing, so the
    // reservation must release itself - and the SAME result WITH a node_sha256 must NOT be settled, because then
    // something was written and the outcome is the unknown the guard exists for.
    let _lock=ENV_LOCK.lock().unwrap_or_else(|e|e.into_inner());
    let home=std::env::temp_dir().join(format!("wa-settle-refused-{}",std::process::id()));
    let previous=std::env::var_os("WASM_AGENT_HOME");
    std::env::set_var("WASM_AGENT_HOME",&home);
    let id="1796603855670497873-1682146-00000000000000000000";
    let dir=sentinel_dir().join("deploy-protocol").join(id);
    std::fs::create_dir_all(&dir).unwrap();
    let effect=json!({"schema":1,"id":id,"expected_sha":"a".repeat(40),"tree":"b".repeat(40),"phase":"admitted"});
    std::fs::write(dir.join("effect.json"),serde_json::to_vec(&effect).unwrap()).unwrap();
    let active=json!({"schema":1,"id":id,"expected_sha":effect["expected_sha"],"tree":effect["tree"],"phase":"admitted"});
    std::fs::write(sentinel_dir().join("protocol-effect.json"),serde_json::to_vec(&active).unwrap()).unwrap();
    // (1) a refusal with nothing installed settles.
    let refused=json!({"verdict":"failed","ok":false,"node_sha256":"","detail":"refused(target_not_proven): no release"});
    std::fs::write(dir.join("result.json"),serde_json::to_vec(&refused).unwrap()).unwrap();
    assert!(deploy_protocol::settle_refused(&active).unwrap());
    let settled:Value=serde_json::from_slice(&std::fs::read(sentinel_dir().join("protocol-effect.json")).unwrap()).unwrap();
    assert_eq!(settled["phase"],"aborted_preinstall");
    assert!(deploy_protocol::reservation_released(&settled).unwrap(),"the reservation must be released by evidence");
    let receipt:Value=serde_json::from_slice(&std::fs::read(dir.join("preinstall-retirement.json")).unwrap()).unwrap();
    assert_eq!(receipt["installation_occurred"],json!(false));
    assert_eq!(receipt["effect_replayed"],json!(false));
    // (2) the same refusal WITH bytes installed is never settled.
    std::fs::write(sentinel_dir().join("protocol-effect.json"),serde_json::to_vec(&active).unwrap()).unwrap();
    let installed=json!({"verdict":"failed","ok":false,"node_sha256":"c".repeat(64),"detail":"refused(target_not_proven): no release"});
    std::fs::write(dir.join("result.json"),serde_json::to_vec(&installed).unwrap()).unwrap();
    assert!(!deploy_protocol::settle_refused(&active).unwrap(),"an install that wrote bytes keeps its refusal");
    // (3) a different effect on the reservation is never settled by this request's evidence.
    let mut other=active.clone();other["tree"]=json!("d".repeat(40));
    assert!(!deploy_protocol::settle_refused(&other).unwrap());
    match previous {Some(v)=>std::env::set_var("WASM_AGENT_HOME",v),None=>std::env::remove_var("WASM_AGENT_HOME")}
}
#[test]
fn a_top_level_session_retires_a_refused_deploy_after_the_node_restarted() {
    // Measured 07/12: the reservation of a deploy refused with `refused(target_not_proven)` outlived a node restart.
    // `retire-preinstall` then answered `preinstall_target_generation_changed` to everyone, and inside a turn it
    // answered `requires_external_executor` before reading anything. No node runs in this fixture at all, and the
    // turn marker is set: the installer's own record is enough, and the role (not the turn) is the door.
    let _lock=ENV_LOCK.lock().unwrap_or_else(|e|e.into_inner());
    let home=std::env::temp_dir().join(format!("wa-retire-by-role-{}",std::process::id()));
    let previous=std::env::var_os("WASM_AGENT_HOME");let turn=std::env::var_os("WASM_AGENT_IN_TURN");let role=std::env::var_os("WASM_AGENT_PROVENANCE");
    std::env::set_var("WASM_AGENT_HOME",&home);std::env::set_var("WASM_AGENT_IN_TURN","1");std::env::set_var("WASM_AGENT_PROVENANCE","orchestrator");
    let id="1796603855670497873-1682146-00000000000000000000";
    let dir=sentinel_dir().join("deploy-protocol").join(id);
    std::fs::create_dir_all(&dir).unwrap();
    let effect=json!({"schema":1,"id":id,"expected_sha":"a".repeat(40),"tree":"b".repeat(40),"phase":"admitted","target_pid":238875,"target_created":1457544});
    std::fs::write(dir.join("effect.json"),serde_json::to_vec(&effect).unwrap()).unwrap();
    let active=effect.clone();
    let reserve=||std::fs::write(sentinel_dir().join("protocol-effect.json"),serde_json::to_vec(&active).unwrap()).unwrap();
    // (1) bytes were installed: the record settles nothing, and the verb goes on to its generation proof and fails.
    reserve();
    let installed=json!({"verdict":"failed","ok":false,"node_sha256":"c".repeat(64),"detail":"refused(target_not_proven): no release"});
    std::fs::write(dir.join("result.json"),serde_json::to_vec(&installed).unwrap()).unwrap();
    let kept=deploy_protocol::retire_preinstall(id,"fixture").unwrap_err().to_string();
    assert!(!kept.contains("external_executor"),"a top-level session is not refused for being in a turn: {kept}");
    let still:Value=serde_json::from_slice(&std::fs::read(sentinel_dir().join("protocol-effect.json")).unwrap()).unwrap();
    assert_eq!(still["phase"],"admitted","an install that wrote bytes keeps its reservation");
    // (2) a child is turned away before anything is read.
    std::env::set_var("WASM_AGENT_PROVENANCE","child");
    assert!(deploy_protocol::retire_preinstall(id,"fixture").unwrap_err().to_string().contains("coordinator_only"));
    std::env::set_var("WASM_AGENT_PROVENANCE","orchestrator");
    // (3) the installer refused and installed nothing: retired, with the receipt the reservation is released by.
    let refused=json!({"verdict":"failed","ok":false,"node_sha256":"","detail":"refused(target_not_proven): no release"});
    std::fs::write(dir.join("result.json"),serde_json::to_vec(&refused).unwrap()).unwrap();
    let receipt=deploy_protocol::retire_preinstall(id,"verified: nothing installed").unwrap();
    assert_eq!(receipt["installation_occurred"],json!(false));assert_eq!(receipt["effect_replayed"],json!(false));
    assert_eq!(receipt["operator_reason"],json!("verified: nothing installed"));
    let settled:Value=serde_json::from_slice(&std::fs::read(sentinel_dir().join("protocol-effect.json")).unwrap()).unwrap();
    assert_eq!(settled["phase"],"aborted_preinstall");
    assert!(deploy_protocol::reservation_released(&settled).unwrap(),"released by evidence, with no node running");
    match previous {Some(v)=>std::env::set_var("WASM_AGENT_HOME",v),None=>std::env::remove_var("WASM_AGENT_HOME")}
    match turn {Some(v)=>std::env::set_var("WASM_AGENT_IN_TURN",v),None=>std::env::remove_var("WASM_AGENT_IN_TURN")}
    match role {Some(v)=>std::env::set_var("WASM_AGENT_PROVENANCE",v),None=>std::env::remove_var("WASM_AGENT_PROVENANCE")}
    let _=std::fs::remove_dir_all(home);
}
