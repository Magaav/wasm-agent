//! Durable acknowledgement is not an installation result. Legacy requests retain legacy behavior.
use super::*;
#[cfg(test)]
#[path="protocol_reconcile_tests.rs"]
mod reconcile_tests;
#[path="codemode_preinstall.rs"]
mod codemode_preinstall;
#[cfg(test)]
#[path="protocol_codemode_tests.rs"]
mod codemode_tests;

pub(crate) fn reserved(id: &str) -> bool {
    !id.is_empty() && id.bytes().all(|b|b.is_ascii_alphanumeric() || b==b'-') && sentinel_dir().join("deploy-protocol").join(id).join("intent.json").exists()
}
pub(crate) fn fence(request: &Value,id: &str) -> Result<()> {
    if reserved(id) {
        let original:Value=serde_json::from_slice(&std::fs::read(sentinel_dir().join("deploy-protocol").join(id).join("intent.json"))?)?;
        if original != *request { bail!("immutable_intent_mismatch"); }
    }
    Ok(())
}
pub(crate) fn validate(request: &Value, id: &str) -> Result<()> {
    fence(request,id)?;
    if request.get("expected_sha").is_none() { return Ok(()); }
    let sha = request["expected_sha"].as_str().unwrap_or("");
    if request["verb"] != "deploy" || sha.len() != 40 || !sha.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("expected_sha requires deploy and a full 40-character source SHA");
    }
    if request["id"].as_str() != Some(id) { bail!("request id does not match durable filename"); }
    if request["queued_at"].as_u64().filter(|n| *n > 0).is_none() { bail!("missing queued_at"); }
    if request["queued_at"].as_u64().unwrap_or(0) > now_epoch() { bail!("future_queued_at"); }
    if request["session"].as_str().unwrap_or("").is_empty() { bail!("protocol deploy requires parent session: add --session <id of the top-level session that receives the result>"); }
    if request.get("owner").is_some() && request["owner"].as_str().filter(|s|!s.is_empty()).is_none() { bail!("invalid_owner_scope"); }
    for field in ["prompt","reason"] { if request.get(field).is_some() && !request[field].is_string() { bail!("invalid_text_field:{field}"); } }
    // The list is closed on purpose, and "requeued" is not on it: a request that failed at its bound comes back
    // as the intent it was, and the fact that it came back lives beside the box (main.rs requeued_at), never in it.
    let object=request.as_object().context("request_not_object")?;
    if object.keys().any(|k| !["verb","id","expected_sha","queued_at","session","owner","prompt","reason"].contains(&k.as_str())) { bail!("unknown_intent_field"); }
    if id.is_empty() || !id.bytes().all(|b|b.is_ascii_alphanumeric() || b==b'-') { bail!("unsafe_request_id"); }
    Ok(())
}

pub(crate) fn record(request: &Value, id: &str, phase: &str, detail: &str) -> Result<()> {
    if request.get("expected_sha").is_none() { return Ok(()); }
    if id.is_empty() || !id.bytes().all(|b|b.is_ascii_alphanumeric() || b == b'-') { bail!("unsafe request filename identity"); }
    let dir = sentinel_dir().join("deploy-protocol").join(id);
    std::fs::create_dir_all(&dir)?;
    let lock=std::fs::OpenOptions::new().create(true).truncate(false).read(true).write(true).open(dir.join("intake.lock"))?;
    lock.lock()?;
    // First observation remains immutable, including across watcher replacement.
    let intent = dir.join("intent.json");
    if intent.exists() {
        let original:Value=serde_json::from_slice(&std::fs::read(&intent)?)?;
        if original != *request { bail!("immutable_intent_mismatch"); }
    } else { wa_operation::atomic_json(&intent, request)?; }
    let ack = dir.join("ack.json");
    if !ack.exists() {
        wa_operation::atomic_json(&ack, &json!({"schema":1,"id":id,"expected_sha":request["expected_sha"],
            "session":request["session"],"owner":request["owner"],"queued_at":request["queued_at"],"phase":phase,
            "detail":detail,"at":now_epoch()}))?;
    }
    if phase=="held" && dir.join("state.json").exists() {
        let state:Value=serde_json::from_slice(&std::fs::read(dir.join("state.json"))?)?;
        // A terminal state is not rewritten by a later hold. "withdrawn" belongs here for the same reason as the
        // four: the operator's withdrawal (main::withdraw_request) settled this deploy, and a tick that re-recorded
        // it as held would reopen a report the session has already been given.
        if ["spawned","failed","verified","unknown","withdrawn"].contains(&state["phase"].as_str().unwrap_or("")) {return Ok(());}
    }
    wa_operation::atomic_json(&dir.join("state.json"), &json!({"schema":1,"id":id,
        "expected_sha":request["expected_sha"],"session":request["session"],
        "queued_at":request["queued_at"],"phase":phase,"detail":detail,"at":now_epoch()}))?;
    Ok(())
}

/// Cheap durable observation. No health, source lookup or effect admission.
pub(crate) fn intake(request: &Value, id: &str) -> Result<()> {
    if request.get("expected_sha").is_none() && !reserved(id) { return Ok(()); }
    let result=validate(request,id).and_then(|_|record(request,id,"held","acknowledged; effect awaits owner/source/target/hook admission"));
    if let Err(error)=result {
        let safe=id.bytes().map(|b|format!("{b:02x}")).collect::<String>();
        let dir=sentinel_dir().join("intake-problems").join(safe);
        std::fs::create_dir_all(&dir)?;
        let evidence=json!({"id":id,"observed":request,"phase":"problem","detail":error.to_string(),"at":now_epoch()});
        let name=format!("{}-{}.json",now_epoch(),std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?.as_nanos());
        wa_operation::atomic_json(&dir.join(name),&evidence)?;
        // Preserve original ack/intent. Latest problem is separately discoverable.
        wa_operation::atomic_json(&dir.join("latest.json"),&evidence)?;
        bail!("{error}");
    }
    Ok(())
}

/// Whether a protocol deploy may be dispatched. The reason it may not is a named value, because a
/// silent `continue` made a blocked protocol request look merely queued: the request stayed in the box
/// with no durable statement of what was missing, and nobody could act on it.
pub(crate) fn ready() -> bool {
    not_ready_reason().is_none()
}

/// Why a protocol deploy is not dispatchable right now, or `None` when it is. Both prerequisites are
/// local facts the watcher can prove: the installed runtime source record, and the return hook that
/// carries the install result back to the parent session.
pub(crate) fn not_ready_reason() -> Option<String> {
    let binary=installed_binary();
    let record=binary.parent().map(|parent|parent.join("runtime-worktree.txt"));
    if !record.as_deref().is_some_and(Path::is_file) {
        return Some(format!("deploy_protocol_not_ready: {} is missing; the exact-source deploy cannot resolve its runtime tree",
            record.map(|path|path.display().to_string()).unwrap_or_else(||"(no install parent)".into())));
    }
    match jobs::store().get("onSentinelReturn") {
        Ok(job) if hook_ready(&job) => None,
        Ok(_) => Some("deploy_protocol_not_ready: the onSentinelReturn hook is present but disabled or not an enabled sentinel.return event wake".into()),
        Err(error) => Some(format!("deploy_protocol_not_ready: the onSentinelReturn hook store is unreadable ({error})")),
    }
}

pub(crate) fn hook_ready(job:&Value) -> bool {
    job["enabled"]==true && job["trigger"]["kind"]=="event"
        && job["trigger"]["topic"]=="sentinel.return" && job["action"]["kind"]=="wake"
        && job["action"]["dedupe_key"]=="event_key"
}

/// Validate every privileged input again in the effect worker. Reservations survive replacement;
/// even a spawn error is uncertain and never an automatic second effect.
pub(crate) fn admit(request:&Value) -> Result<PathBuf> {
    let id=request["id"].as_str().context("protocol_id_missing")?;
    validate(request,id)?;
    let owner=request["owner"].as_str().filter(|s|!s.is_empty()).context("protocol_owner_required")?;
    let binding=sentinel_return::bind_parent(id)?;
    if binding["owner"]!=owner {bail!("protocol_owner_mismatch");}
    let job=jobs::store().get("onSentinelReturn").map_err(|e|anyhow::anyhow!(e.to_string()))?;
    if !hook_ready(&job) {bail!("return_hook_not_ready");}
    let script=canonical_script(request["expected_sha"].as_str().context("protocol_sha_missing")?)?;
    let target=verify_target(node_port(),true).map_err(|error|anyhow::anyhow!("protocol_native_target_not_owned: {error:#}"))?;
    let dir=sentinel_dir().join("deploy-protocol").join(id);
    let install_lock=std::fs::OpenOptions::new().create(true).truncate(false).read(true).write(true).open(sentinel_dir().join("protocol-effect.lock"))?;
    install_lock.lock()?;
    let active_file=sentinel_dir().join("protocol-effect.json");
    if active_file.exists() {
        let active:Value=serde_json::from_slice(&std::fs::read(&active_file)?)?;
        if !reservation_released(&active)? {
            // BEFORE the refusal: an effect whose own installer REFUSED has no unknown outcome, so it settles
            // itself and releases its reservation (settle_refused says why this is not a replay).
            settle_refused(&active)?;
            let now:Value=serde_json::from_slice(&std::fs::read(&active_file)?)?;
            if !reservation_released(&now)? {bail!("prior_protocol_effect_unsettled:{}; reconcile, never replay",now["id"]);}
        }
    }
    let lock=std::fs::OpenOptions::new().create(true).truncate(false).read(true).write(true).open(dir.join("effect.lock"))?;
    lock.lock()?;
    if dir.join("effect.json").exists() {bail!("effect_already_reserved; reconcile, never replay");}
    fence(request,id)?;
    let source=script.parent().and_then(Path::parent).context("source_parent_missing")?;
    let digest=ring::digest::digest(&ring::digest::SHA256,&std::fs::read(&script)?).as_ref().iter().map(|b|format!("{b:02x}")).collect::<String>();
    let facts=json!({"id":id,"expected_sha":request["expected_sha"],"tree":git(source,&["rev-parse","HEAD^{tree}"])?,
        "parent":binding["parent"],"owner":binding["owner"],"source":source,"script":script,"script_sha256":digest,
        "target_pid":target,"target_created":instance::process_start(target),"watcher_pid":std::process::id(),"at":now_epoch(),"phase":"admitted"});
    wa_operation::atomic_json(&dir.join("effect.json"),&facts)?;
    wa_operation::atomic_json(&active_file,&facts)?;
    record(request,id,"spawned","effect reserved before spawn; outcome requires fresh actual installer verification")?;
    Ok(script)
}

pub(crate) fn verify_install(id:&str) -> Result<Value> {
    verify_install_inner(id, None, false)
}

// Compare the full admitted generation, not just a request id/source. A reused
// or replaced reservation cannot be settled by an earlier request's proof.
fn same_effect(active:&Value,effect:&Value)->bool {
    let (Some(mut active),Some(mut effect))=(active.as_object().cloned(),effect.as_object().cloned()) else {return false;};
    for key in ["phase","verified_at","retired_at"] {active.remove(key);effect.remove(key);}
    active==effect
}

/// A REFUSED INSTALLER MUST NOT BOLT THE DOOR (06/12, measured): a deploy refused with
/// `refused(target_not_proven)` left the reservation `admitted`, and every later deploy was refused for thirteen
/// hours until an operator deleted the record by hand. The outcome was never unknown: the installer's own result
/// says it exited before touching the install.
///
/// Evidence read, never assumed: `result.json` with `ok:false`, an EMPTY `node_sha256` (nothing was installed) and
/// a detail starting `refused(`. Any other failure keeps the reservation and its refusal, because a half-installed
/// node is exactly the unknown this guard exists for. No installer is replayed and no return cursor is reset.
pub(crate) fn settle_refused(active:&Value)->Result<bool> {
    if active["phase"].as_str()!=Some("admitted") {return Ok(false);}
    let id=active["id"].as_str().context("settle_refused_id_missing")?;
    let dir=sentinel_dir().join("deploy-protocol").join(id);
    let effect:Value=serde_json::from_slice(&std::fs::read(dir.join("effect.json"))?)?;
    if !same_effect(active,&effect) {return Ok(false);}
    let result:Value=match std::fs::read(dir.join("result.json")) {Ok(raw)=>serde_json::from_slice(&raw)?,Err(_)=>return Ok(false)};
    let detail=result["detail"].as_str().unwrap_or("").to_owned();
    let installed=result["node_sha256"].as_str().unwrap_or("");
    let refused=result["ok"].as_bool()==Some(false) && installed.is_empty() && detail.starts_with("refused(");
    if !refused {return Ok(false);}
    let evidence=dir.join(format!("refused-evidence-{}",std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?.as_nanos()));
    std::fs::create_dir_all(&evidence)?;
    for name in ["intent.json","binding.json","ack.json","effect.json","state.json","result.json"] {
        let file=dir.join(name);if file.exists(){std::fs::copy(&file,evidence.join(name))?;}
    }
    std::fs::copy(sentinel_dir().join("protocol-effect.json"),evidence.join("reservation.json"))?;
    let receipt=json!({"ok":true,"id":id,"effect":effect,"reason":"the installer refused before installing",
        "at":now_epoch(),"failure_class":"refused_preinstall","installation_occurred":false,
        "effect_replayed":false,"reservation_released":true,"detail":detail,"evidence":evidence});
    wa_operation::atomic_json(&dir.join("preinstall-retirement.json"),&receipt)?;
    let mut settled=active.clone();
    settled["phase"]=json!("aborted_preinstall");settled["retired_at"]=json!(now_epoch());
    wa_operation::atomic_json(&sentinel_dir().join("protocol-effect.json"),&settled)?;
    audit("protocol-effect-refused-settled",id,&detail);
    Ok(true)
}
pub(crate) fn reservation_released(active:&Value)->Result<bool> {
    if active["phase"]=="verified" {return Ok(true);}
    if active["phase"]!="aborted_preinstall" {return Ok(false);}
    let id=active["id"].as_str().context("preinstall_receipt_id_missing")?;
    let receipt:Value=serde_json::from_slice(&std::fs::read(sentinel_dir().join("deploy-protocol").join(id).join("preinstall-retirement.json"))?)?;
    Ok(receipt["ok"]==true && receipt["installation_occurred"]==false && receipt["effect_replayed"]==false
        && receipt["reservation_released"]==true && same_effect(active,&receipt["effect"]))
}

/// Retire ONLY an installer positively known to have exited before replacement:
/// exact capture + unchanged live target creation generation + exact retained source.
/// This never calls the installer or claims installation verification.
pub(crate) fn retire_preinstall(id:&str,reason:&str)->Result<Value> {
    // BY ROLE, NOT BY "INSIDE A TURN" (Victor, 07/12): a top-level session retires its own refused deploy; only a
    // child (a subagent) is turned away. The turn marker used to refuse here too, which made every refused deploy
    // wait for a human at a shell.
    if std::env::var("WASM_AGENT_PROVENANCE").as_deref()==Ok("child") {bail!("sentinel_coordinator_only: preinstall retirement requires external operator");}
    if reason.trim().is_empty() || reason.len()>600 || reason.contains(['\n','\r','\0']) {bail!("preinstall_reason_required");}
    if id.is_empty() || !id.bytes().all(|b|b.is_ascii_alphanumeric()||b==b'-') {bail!("preinstall_id_invalid");}
    let lock=open_lock(&sentinel_dir().join("protocol-effect.lock"))?;lock.lock()?;
    let dir=sentinel_dir().join("deploy-protocol").join(id);
    // THE INSTALLER'S OWN REFUSAL NEEDS NO LIVE GENERATION (measured 07/12: the node restarted overnight and this
    // verb answered `preinstall_target_generation_changed` for ever, to the operator as well, over a result that said
    // `refused(target_not_proven) ... Nothing was built`). The generation proof below exists for an installer that
    // left no result of its own; one that recorded its refusal and an empty node_sha256 is settled by that record,
    // the same rule and the same receipt `admit` applies (settle_refused), whatever process is running now.
    if let (Ok(raw_effect),Ok(raw_active))=(std::fs::read(dir.join("effect.json")),std::fs::read(sentinel_dir().join("protocol-effect.json"))) {
        if let (Ok(effect),Ok(active))=(serde_json::from_slice::<Value>(&raw_effect),serde_json::from_slice::<Value>(&raw_active)) {
            if same_effect(&active,&effect) && active["phase"]=="admitted" && settle_refused(&active)? {
                let mut receipt:Value=serde_json::from_slice(&std::fs::read(dir.join("preinstall-retirement.json"))?)?;
                receipt["operator_reason"]=json!(reason);
                wa_operation::atomic_json(&dir.join("preinstall-retirement.json"),&receipt)?;
                return Ok(receipt);
            }
        }
    }
    let intent:Value=serde_json::from_slice(&std::fs::read(dir.join("intent.json"))?)?;validate(&intent,id)?;
    let binding=sentinel_return::bind_parent(id)?;
    if binding["owner"]!=intent["owner"] {bail!("preinstall_owner_mismatch");}
    let effect:Value=serde_json::from_slice(&std::fs::read(dir.join("effect.json"))?)?;
    let mut active:Value=serde_json::from_slice(&std::fs::read(sentinel_dir().join("protocol-effect.json"))?)?;
    if !same_effect(&active,&effect) || active["phase"]!="admitted" {bail!("preinstall_reservation_mismatch");}
    let root=canonical_root()?;let current=git(&root,&["rev-parse","HEAD"])?;
    // The proven pin, not the tip (Fable 30/11): the script this proof judges is the one at the expected sha. An effect
    // recorded before proven pins named the canonical checkout's own deploy.sh (the codemode preinstall's fixed source
    // among them) and is judged by the rule it was admitted under.
    let recorded=Path::new(effect["script"].as_str().unwrap_or(""));
    if instance::same_path(recorded,&root.join("scripts/deploy.sh")) {
        canonical_tip_script(&current)?;
    } else {
        let pinned=canonical_script(intent["expected_sha"].as_str().context("preinstall_sha_missing")?)?;
        if !instance::same_path(recorded,&pinned) {bail!("preinstall_script_path_mismatch");}
    }
    git(&root,&["merge-base","--is-ancestor",intent["expected_sha"].as_str().context("preinstall_sha_missing")?,&current])?;
    let script=git(&root,&["show",&format!("{}:scripts/deploy.sh",intent["expected_sha"].as_str().unwrap())])?;
    // Git stdout trim affects the final newline; digest the blob through output, not git()'s text view.
    let raw=quiet_command("git").arg("-C").arg(&root).args(["show",&format!("{}:scripts/deploy.sh",intent["expected_sha"].as_str().unwrap())]).output()?;
    if !raw.status.success() || hex_digest(&raw.stdout)!=effect["script_sha256"].as_str().unwrap_or("") {bail!("preinstall_script_identity_mismatch");}
    if !script.contains("# 1. Clean.") || !script.contains("installing through upgrade.sh") {bail!("preinstall_script_contract_unrecognized");}
    let target=verify_target(node_port(),true)?;
    if effect["target_pid"].as_u64()!=Some(target as u64) || effect["target_created"].as_u64()!=instance::process_start(target) {bail!("preinstall_target_generation_changed");}
    let node:Value=serde_json::from_slice(&std::fs::read(sentinel_dir().join("node.json"))?)?;
    let binary=installed_binary();
    if node["pid"]!=target || node["process_start"]!=effect["target_created"] || node["binary_sha256"].as_str()!=Some(hex_digest(&std::fs::read(&binary)?).as_str()) {bail!("preinstall_node_artifact_changed");}
    let state:Value=serde_json::from_slice(&std::fs::read(dir.join("state.json"))?)?;
    if state["id"]!=id || state["expected_sha"]!=intent["expected_sha"] || effect["id"]!=id
        || effect["expected_sha"]!=intent["expected_sha"] || !instance::same_path(&root,Path::new(effect["source"].as_str().unwrap_or(""))) {bail!("preinstall_source_or_state_mismatch");}
    let capture=std::fs::read(deploy_capture_path())?;let text=std::str::from_utf8(&capture)?;
    let late_result=dir.join("result.json");
    let (stanza,failure_class,retained_helper)=if late_result.exists() {
        let result:Value=serde_json::from_slice(&std::fs::read(&late_result)?)?;
        let exit:Value=serde_json::from_slice(&std::fs::read(dir.join("process-exit.json"))?)?;
        if effect["script_sha256"]==codemode_preinstall::SCRIPT {
            let helper=codemode_preinstall::source(&root,&intent,&effect)?;
            if !instance::same_path(Path::new(effect["script"].as_str().unwrap_or("")),&root.join("scripts/deploy.sh")) {bail!("preinstall_codemode_script_path_mismatch");}
            codemode_preinstall::generation(&intent,&effect,&active,&binding,&state,&node,target,instance::process_start(target),&hex_digest(&std::fs::read(&binary)?))?;
            (codemode_preinstall::capture(&intent,&effect,&state,text,&result,&exit,&hex_digest(&helper))?,"codemode_rg_preflight",Some(helper))
        }else{(embedded_preinstall_capture(&intent,&effect,&state,text,&result,&exit)?,"embedded_runtime_check",None)}
    }else{(preinstall_capture(&intent,&effect,&state,text)?,"early_path",None)};
    if verify_target(node_port(),true)?!=target || instance::process_start(target)!=effect["target_created"].as_u64()
        || node["binary_sha256"].as_str()!=Some(hex_digest(&std::fs::read(&binary)?).as_str()) {bail!("preinstall_target_changed_during_proof");}
    if retained_helper.is_some() {
        if git(&root,&["rev-parse","HEAD"])?!=current {bail!("preinstall_codemode_source_changed_during_proof");}
        canonical_tip_script(&current)?;codemode_preinstall::source(&root,&intent,&effect)?;
        let current_node:Value=serde_json::from_slice(&std::fs::read(sentinel_dir().join("node.json"))?)?;
        if current_node!=node {bail!("preinstall_codemode_node_record_changed_during_proof");}
    }
    let evidence=dir.join(format!("preinstall-evidence-{}",std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?.as_nanos()));std::fs::create_dir_all(&evidence)?;
    for name in ["intent.json","binding.json","ack.json","effect.json","state.json","result.json","process-exit.json","return-status.json","observation.json"] {let file=dir.join(name);if file.exists(){std::fs::copy(file,evidence.join(name))?;}}
    if let Some(helper)=retained_helper {
        codemode_preinstall::archive_json(&dir,&evidence)?;
        std::fs::copy(sentinel_dir().join("node.json"),evidence.join("node.json"))?;
        std::fs::write(evidence.join("retained-deploy.sh"),&raw.stdout)?;
        std::fs::write(evidence.join("retained-codemode-build.mjs"),helper)?;
    }
    std::fs::copy(sentinel_dir().join("protocol-effect.json"),evidence.join("reservation.json"))?;
    std::fs::write(evidence.join("deploy.out"),&capture)?;std::fs::write(evidence.join("exact-stanza.txt"),stanza)?;
    let mut receipt=json!({"ok":true,"id":id,"effect":effect,"reason":reason,"at":now_epoch(),"target_pid":target,
        "target_created":instance::process_start(target),"capture_sha256":hex_digest(&capture),"evidence":evidence,
        "failure_class":failure_class,"installation_occurred":false,"effect_replayed":false,"reservation_released":true});
    if failure_class=="codemode_rg_preflight" {receipt["notification_state_preserved"]=json!(true);}
    wa_operation::atomic_json(&dir.join("preinstall-retirement.json"),&receipt)?;
    active["phase"]=json!("aborted_preinstall");active["retired_at"]=json!(now_epoch());
    wa_operation::atomic_json(&sentinel_dir().join("protocol-effect.json"),&active)?;
    if failure_class!="codemode_rg_preflight" {
        record(&intent,id,"failed","explicit unchanged-target pre-install retirement; original failure preserved; no installation or replay")?;
    } // This class leaves state/notification originals byte-for-byte untouched.
    Ok(receipt)
}
fn hex_digest(bytes:&[u8])->String {ring::digest::digest(&ring::digest::SHA256,bytes).as_ref().iter().map(|b|format!("{b:02x}")).collect()}
fn owned_preinstall_stanza<'a>(intent:&Value,effect:&Value,state:&Value,text:&'a str)->Result<&'a str> {
    let header=deploy_capture_header(Path::new(effect["script"].as_str().context("preinstall_script_missing")?),intent["reason"].as_str().unwrap_or(""),"detached",effect["at"].as_u64().context("preinstall_at_missing")?);
    let positions=text.match_indices(&header).collect::<Vec<_>>();if positions.len()!=1 {bail!("preinstall_capture_not_unique");}
    let tail=&text[positions[0].0+header.len()..];
    let pid=state["detail"].as_str().and_then(|s|s.strip_prefix("pid ")).and_then(|s|s.split(',').next()).and_then(|s|s.parse::<u32>().ok()).context("preinstall_spawn_pid_missing")?;
    let ending=format!("--- deploy pid {pid} exited with exit code: 1 after ");
    let stop=tail.find(&ending).context("preinstall_owned_exit_missing")?;
    let end=tail[stop..].find('\n').map(|n|stop+n+1).context("preinstall_owned_exit_incomplete")?;
    let duration=&tail[stop+ending.len()..end-1];
    if !duration.ends_with('s') || duration[..duration.len()-1].parse::<f64>().ok().is_none_or(|v|!v.is_finite()||v<0.0) {bail!("preinstall_exit_duration_invalid");}
    let stanza=&tail[..end];
    if stanza[..stop].contains("--- deploy") {bail!("preinstall_capture_boundary_unproven");}
    Ok(stanza)
}
fn preinstall_capture<'a>(intent:&Value,effect:&Value,state:&Value,text:&'a str)->Result<&'a str> {
    let stanza=owned_preinstall_stanza(intent,effect,state,text)?;
    if !stanza.contains("dirname: command not found") || !stanza.contains("date: command not found")
        || !stanza.contains("deploy: the tree has  uncommitted change(s); commit or stash them first")
        || stanza.contains("deploy: building") || stanza.contains("installing through upgrade.sh") || stanza.contains("upgrade:")
        {bail!("preinstall_capture_boundary_unproven");}
    Ok(stanza)
}

// Deliberately narrow historical contract, not a generic failed-result escape.
// This exact retained script's embedded check precedes scratch startup/install;
// its fail() writes only failure records then exits. A future script needs new proof.
const EMBEDDED_PREINSTALL_SCRIPT:&str="6d35ec43563d92d560a3d63acdb0676a56424827f0220b7e26ab7d25cd4862b1";
fn embedded_preinstall_capture<'a>(intent:&Value,effect:&Value,state:&Value,text:&'a str,result:&Value,exit:&Value)->Result<&'a str> {
    if effect["script_sha256"]!=EMBEDDED_PREINSTALL_SCRIPT {bail!("preinstall_embedded_script_contract_unrecognized");}
    let expected=intent["expected_sha"].as_str().context("preinstall_sha_missing")?;
    if expected.len()!=40 || result["ok"]!=false || result["request_id"]!=intent["id"] || result["expected_sha"]!=intent["expected_sha"]
        || result["detail"]!="embedded runtime check failed; not installing it" || result["reason"]!=intent["reason"]
        || result["commit"]!=&expected[..8] || result["branch"]!="main"
        || result["node_sha256"]!="" || result["sentinel_sha256"]!="" || result["watcher_pid"]!="" {bail!("preinstall_embedded_result_unproven");}
    let pid=state["detail"].as_str().and_then(|s|s.strip_prefix("pid ")).and_then(|s|s.split(',').next()).and_then(|s|s.parse::<u64>().ok()).context("preinstall_spawn_pid_missing")?;
    if exit["schema"]!=1 || exit["id"]!=intent["id"] || exit["expected_sha"]!=intent["expected_sha"]
        || !same_effect(&exit["effect"],effect) || exit["pid"].as_u64()!=Some(pid)
        || exit["exit"]["wait_ok"]!=true || exit["exit"]["success"]!=false || exit["exit"]["code"]!=1
        || exit["effect_replayed"]!=false || exit["installation_verified"]!=false
        || exit["at"].as_u64().is_none_or(|at|at<effect["at"].as_u64().unwrap_or(u64::MAX))
        || exit["elapsed_ms"].as_u64().is_none() {bail!("preinstall_embedded_native_exit_unproven");}
    let stanza=owned_preinstall_stanza(intent,effect,state,text)?;
    if !stanza.contains("deploy: embedded runtime check failed; not installing it")
        || stanza.contains("installing through upgrade.sh") || stanza.contains("upgrade:")
        || stanza.contains("deploy: the new binary answers on a scratch port") {bail!("preinstall_embedded_boundary_unproven");}
    let suffix=format!("--- deploy pid {pid} exited with exit code: 1 after ");
    let duration=stanza.split(&suffix).nth(1).and_then(|s|s.split('s').next()).context("preinstall_embedded_duration_missing")?;
    // watch_deploy_exit prints as_secs_f32() with ONE decimal, while the native
    // JSON record retains integer milliseconds. Match that producer format,
    // not a made-up 1ms precision (historical 8593ms was captured as 8.6s).
    let rendered=format!("{:.1}",exit["elapsed_ms"].as_u64().unwrap() as f32/1000.0);
    if duration!=rendered {bail!("preinstall_embedded_exit_duration_mismatch");}
    Ok(stanza)
}

/// Explicit verification-only recovery after a terminal failed return. Never
/// reset observer/delivery cursors or call the installer. Original evidence stays.
pub(crate) fn reconcile(id:&str,reason:&str)->Result<Value> {
    // By role (Victor, 07/12): a top-level session reconciles its own deploy; only a child is turned away.
    if std::env::var("WASM_AGENT_PROVENANCE").as_deref()==Ok("child") {bail!("sentinel_coordinator_only: protocol reconcile is a top-level session's or the operator's");}
    if reason.trim().is_empty() || reason.len()>600 || reason.contains(['\n','\r','\0']) {bail!("protocol_reconcile_reason_required");}
    verify_install_inner(id,Some(reason),false)
}

fn historical_native_identity()->Result<Value> {
    let node=verify_target(node_port(),true).context("historical_native_node_not_owned")?;
    if watcher_state()?!=WatcherState::Running {bail!("historical_watcher_lifetime_unconfirmed");}
    let watcher:u32=std::fs::read_to_string(pid_path())?.trim().parse()?;
    let installed=installed_binary();let sentinel=installed.parent().context("historical_install_parent")?.join(if cfg!(windows){"wa-sentinel.exe"}else{"wa-sentinel"});
    let image=instance::process_image(watcher).context("historical_watcher_image_missing")?;
    if !instance::same_path(&image,&sentinel) {bail!("historical_watcher_image_mismatch");}
    Ok(json!({"node":node,"node_created":instance::process_start(node).context("historical_node_creation_missing")?,
        "watcher":watcher,"watcher_created":instance::process_start(watcher).context("historical_watcher_creation_missing")?}))
}

/// Explicit historical verification: current published main may have advanced,
/// but installed source/artifacts must still match the original admitted effect.
pub(crate) fn reconcile_historical(id:&str,reason:&str)->Result<Value> {
    // By role (Victor, 07/12): a top-level session reconciles its own deploy; only a child is turned away.
    if std::env::var("WASM_AGENT_PROVENANCE").as_deref()==Ok("child") {bail!("sentinel_coordinator_only: protocol reconcile is a top-level session's or the operator's");}
    if reason.trim().is_empty() || reason.len()>600 || reason.contains(['\n','\r','\0']) {bail!("protocol_reconcile_reason_required");}
    verify_install_inner(id,Some(reason),true)
}

fn verify_install_inner(id:&str,reconcile_reason:Option<&str>,historical:bool) -> Result<Value> {
    if id.is_empty() || id.len()>200 || !id.bytes().all(|b|b.is_ascii_alphanumeric()||b==b'-') {bail!("protocol_id_invalid");}
    // Hold admission while observing and settling the exact current generation.
    // This is not an effect replay and grants no installation authority.
    let install_lock=std::fs::OpenOptions::new().create(true).truncate(false).read(true).write(true).open(sentinel_dir().join("protocol-effect.lock"))?;
    install_lock.lock()?;
    let dir=sentinel_dir().join("deploy-protocol").join(id);
    let active_file=sentinel_dir().join("protocol-effect.json");
    let effect:Value=serde_json::from_slice(&std::fs::read(dir.join("effect.json")).context("verification_effect_missing")?)?;
    let active=if active_file.exists(){Some(serde_json::from_slice::<Value>(&std::fs::read(&active_file)?)?)}else{None};
    if let Some(reason)=reconcile_reason {
        let active=active.as_ref().context("protocol_reconcile_reservation_missing")?;
        if !same_effect(active,&effect) || !["admitted","verified"].contains(&active["phase"].as_str().unwrap_or("")) {bail!("protocol_reconcile_reservation_mismatch");}
        let generation=dir.join("reconciliations").join(format!("{}-{}",now_epoch(),std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?.as_nanos()));
        std::fs::create_dir_all(&generation)?;
        let generation=std::fs::canonicalize(&generation)?;
        for name in ["intent.json","binding.json","ack.json","effect.json","result.json","state.json","observation.json","return-status.json","pending-return.json","installation-observation.json"] {
            let file=dir.join(name);
            if file.exists(){std::fs::copy(file,generation.join(name)).with_context(||format!("archive reconciliation evidence {name}"))?;}
        }
        std::fs::copy(&active_file,generation.join("reservation.json")).context("archive reconciliation reservation")?;
        wa_operation::atomic_json(&generation.join("intent.json.reconcile"),&json!({"id":id,"reason":reason,"at":now_epoch(),"effect_replayed":false}))?;
    }
    let intent:Value=serde_json::from_slice(&std::fs::read(dir.join("intent.json"))?)?;
    validate(&intent,id)?;
    let binding=sentinel_return::bind_parent(id)?;
    if binding["owner"]!=intent["owner"] {bail!("verification_owner_mismatch");}
    let canonical=canonical_root()?;
    let expected=if historical {git(&canonical,&["rev-parse","HEAD"])?}else{intent["expected_sha"].as_str().context("expected_sha_missing")?.to_owned()};
    // Historical effects were recorded against the canonical checkout itself; every other proof runs from the proven pin.
    let script=if historical {canonical_tip_script(&expected)?} else {canonical_script(&expected)?};
    let root=script.parent().and_then(Path::parent).context("verification_root_missing")?;
    let install=installed_binary().parent().context("install_parent_missing")?.to_path_buf();
    if historical && (!instance::same_path(Path::new(effect["source"].as_str().unwrap_or("")),root)
        || !instance::same_path(Path::new(effect["script"].as_str().unwrap_or("")),&script)) {bail!("historical_effect_source_path_mismatch");}
    let native=if historical {Some(historical_native_identity()?)}else{None};
    let mut command=quiet_command("node");
    if historical {command.arg(root.join("scripts/sentinel-historical-proof.mjs"));}
    else {command.arg(root.join("scripts/sentinel-install-proof.mjs")).arg("verify");}
    let output=command.arg(root).arg(&install).arg(dir.join("intent.json")).arg(dir.join("binding.json")).arg(&dir)
        .env("WA_PORT",node_port().to_string()).env("WA_DEPLOY_ROOT",root).output()?;
    if let Some(native)=native {if historical_native_identity()?!=native {bail!("historical_native_generation_changed");}}
    let nonce=std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?.as_nanos();
    std::fs::write(dir.join(format!("proof-{nonce}.stdout")),&output.stdout)?;
    std::fs::write(dir.join(format!("proof-{nonce}.stderr")),&output.stderr)?;
    if !output.status.success() {bail!("actual_verification_failed:{}",String::from_utf8_lossy(&output.stderr));}
    let proof:Value=serde_json::from_slice(&output.stdout)?;
    if proof["ok"]!=true || proof["request_id"]!=id || proof["expected_sha"]!=intent["expected_sha"]
        || proof["owner"]!=binding["owner"] || proof["parent"]!=binding["parent"] {bail!("actual_verification_identity_mismatch");}
    if historical && (proof["suite"]!="verify-historical-install" || proof["failed"]!=0 || proof["skipped"]!=0
        || proof["current_source"]!=expected || proof["tree"]!=effect["tree"]) {bail!("historical_verification_identity_mismatch");}
    wa_operation::atomic_json(&dir.join(if historical {"historical-verification.json"}else{"verification.json"}),&proof)?;
    if let Some(mut active)=active {
        if active["id"]==id && active["expected_sha"]==intent["expected_sha"] {
            if !same_effect(&active,&effect) {bail!("verification_reservation_generation_mismatch");}
            active["phase"]=json!("verified");active["verified_at"]=proof["at"].clone();
            wa_operation::atomic_json(&active_file,&active)?;
        }
    }
    if reconcile_reason.is_some() {
        audit("protocol-reconciled",id,"fresh actual installation proof settled reservation; no installer replay or return cursor reset");
        return Ok(json!({"ok":true,"id":id,"expected_sha":intent["expected_sha"],"reservation":"verified","effect_replayed":false,
            "original_returns_preserved":true,"proof":proof}));
    }
    Ok(proof)
}

/// Intake has its own read-only lane, so slow health/git/verifier work cannot delay new acknowledgements.
pub(crate) fn scan_intake() -> Result<()> {
    for entry in std::fs::read_dir(sentinel_dir().join("requests"))?.flatten() {
        let path=entry.path();if path.extension().and_then(|v|v.to_str())!=Some("json") {continue;}
        let id=path.file_stem().and_then(|s|s.to_str()).unwrap_or("");
        if let Ok(bytes)=std::fs::read(&path) {
            match serde_json::from_slice::<Value>(&bytes) {
                Ok(v)=>{if let Err(e)=intake(&v,id){audit("intake-problem",id,&e.to_string());}},
                Err(e)=>{let problems=sentinel_dir().join("intake-problems");std::fs::create_dir_all(&problems)?;
                    let safe=id.bytes().map(|b|format!("{b:02x}")).collect::<String>();
                    let hash=ring::digest::digest(&ring::digest::SHA256,&bytes).as_ref().iter().map(|b|format!("{b:02x}")).collect::<String>();
                    let file=problems.join(format!("malformed-{safe}-{hash}.json"));
                    if !file.exists(){wa_operation::atomic_json(&file,&json!({"id":id,"raw_bytes":bytes,"detail":e.to_string(),"at":now_epoch()}))?;}}
            }
        }
    }
    Ok(())
}

fn git(root: &Path, args: &[&str]) -> Result<String> {
    let output = quiet_command("git").arg("-C").arg(root).args(args).output()?;
    if !output.status.success() { bail!("canonical source git check failed: {}", String::from_utf8_lossy(&output.stderr)); }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

/// The tree a deploy would build from: the same override `deploy.sh` honours (`WA_DEPLOY_ROOT`), else the
/// canonical checkout the running binary was installed from.
fn deploy_root() -> Option<PathBuf> {
    std::env::var("WA_DEPLOY_ROOT")
        .ok()
        .map(|value| PathBuf::from(value.trim()))
        .filter(|path| path.is_dir())
        .map(Ok)
        .unwrap_or_else(canonical_root)
        .ok()
}

/// The commit a deploy queued right now would install, recorded into the request file when it is written.
///
/// `request deploy` records this at the moment the request is written, so a later `status` can say what will
/// be installed even after main has moved. It is advisory evidence, never authority: `canonical_script`
/// revalidates the source SHA before building and before swapping, so a stale recorded commit cannot widen
/// what a deploy does - it can only tell an operator what was asked for and when. The rule itself is stated
/// once, in `docs/DEPLOY-TARGET.md`, and both halves cite it.
pub(crate) fn target_commit() -> Option<String> {
    target_commit_at(&deploy_root()?).ok()
}

/// A `git` answer that is allowed to be "no" or "cannot tell" - both are `None`.
///
/// The rule's questions ("is HEAD on this main?", "how far behind is HEAD?") are answered by exit status, and
/// a ref this checkout cannot read must not be read as a yes: `deploy.sh` skips a main it cannot resolve, and
/// so does this. The bailing `git` above stays for what a deploy cannot proceed without.
fn git_answer(root: &Path, args: &[&str]) -> Option<String> {
    quiet_command("git").arg("-C").arg(root).args(args).output().ok()
        .filter(|output| output.status.success())
        .map(|output| String::from_utf8_lossy(&output.stdout).trim().to_string())
}

/// The refs that may name main for `root`, built the way `deploy.sh` rule 2 builds its `MAIN_REFS`:
/// `origin/main` first, then each `wa.deployRemote` remote's main, and only refs this checkout can resolve.
/// The same set, so a request cannot be recorded against a main the installer would never look at.
fn main_refs(root: &Path) -> Vec<String> {
    let mut refs: Vec<String> = Vec::new();
    let mut remotes: Vec<String> = vec!["origin".into()];
    for remote in git(root, &["config", "--get-all", "wa.deployRemote"]).unwrap_or_default().lines() {
        let remote = remote.trim();
        if !remote.is_empty() { remotes.push(remote.to_string()); }
    }
    for remote in remotes {
        let main = format!("{remote}/main");
        if refs.contains(&main) { continue; }
        if git_answer(root, &["rev-parse", "--verify", "-q", &main]).is_some() { refs.push(main); }
    }
    refs
}

/// HEAD, when `deploy.sh` rule 2 would accept it as what to install: on one of `refs` and behind none of
/// them. `None` for a "no" AND for a question this checkout cannot answer - unknown is not a yes, and a
/// recorded target must never name a commit the installer would refuse.
fn installable_head(root: &Path, refs: &[String]) -> Option<String> {
    let head = git_answer(root, &["rev-parse", "HEAD"])?;
    // With no readable main at all deploy.sh's rule 2 does not run; the sentinel does not mirror that
    // unchecked build (docs/DEPLOY-TARGET.md), it records origin/main or nothing.
    if refs.is_empty() { return None; }
    if !refs.iter().any(|main| git_answer(root, &["merge-base", "--is-ancestor", "HEAD", main]).is_some()) {
        return None; // not on a named main: deploy.sh refuses an unmerged branch, and so does this
    }
    for main in refs {
        let behind = git_answer(root, &["rev-list", "--count", &format!("HEAD..{main}")])?;
        if behind != "0" { return None; } // behind a named main: deploy.sh refuses, and so does this
    }
    Some(head)
}

/// What a deploy of `root` would install: the rule stated once in `docs/DEPLOY-TARGET.md`.
///
/// HEAD when `deploy.sh` would accept it; `origin/main` otherwise, which is what a deploy installs once the
/// tree is on main and behind none of them. Never a named remote's main - a `wa.deployRemote` bundle may be
/// days behind, and recording its tip is how every request on `work` came to name `74d48431` while the
/// installer built `345e51be` (24/11) - and never a main that is behind `origin/main`.
///
/// No fetch: this records what this checkout can see when the request is written, and `deploy.sh` fetches and
/// revalidates its mains before it builds. A request must not depend on a network call to be written.
///
/// Split from the root resolution so a fixture repository can prove what a request records, and that what it
/// recorded survives a later move of main.
pub(crate) fn target_commit_at(root: &Path) -> Result<String> {
    let refs = main_refs(root);
    let commit = match installable_head(root, &refs) {
        Some(head) => head,
        None => git(root, &["rev-parse", "origin/main"])
            .context("origin/main is not readable, and HEAD is not on a named main it is not behind")?,
    };
    if commit.len() != 40 || !commit.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("recorded target is not a full commit SHA: {commit}");
    }
    Ok(commit)
}

/// Whether `deploy.sh` would accept `sha` as `--expected-sha` right now. Since 30/11 (Fable, (iv)) that is "this
/// exact PROVEN sha": a commit on origin/main of the tree a deploy would build, with a release that installs it by
/// download (`scripts/lib/deploy-target.sh`, the one owner of that question - asked here, not re-derived). It was
/// "exactly HEAD and exactly origin/main", which made every proven commit behind the tip unrequestable. A text that
/// NAMES a `--expected-sha` command asks this first, so the command it offers is never one the installer must
/// refuse (measured 24/11: the retry hint offered the stale bundle's main).
pub(crate) fn expected_sha_accepted_at(root: &Path, sha: &str) -> bool {
    let sha = sha.trim();
    if sha.len() != 40 || !sha.bytes().all(|b| b.is_ascii_hexdigit()) { return false; }
    git(root, &["merge-base", "--is-ancestor", sha, "origin/main"]).is_ok() && proven_at(root, sha)
}

/// Is `sha` proven - installable by download - by the tree's own `scripts/lib/deploy-target.sh`? A tree without the
/// library (older than 30/11) or a check that cannot run is a "no": unknown is never proven.
///
/// WHY ASKING THE TREE'S OWN LIBRARY IS SAFE (Fable 30/11): what is finally installed is a signed artifact, verified
/// with the trusted keys, and the release lane signs only green shas. A wrong "yes" here cannot install unproven bits;
/// at worst it lets a request reach an installer that then refuses to verify them.
pub(crate) fn proven_at(root: &Path, sha: &str) -> bool {
    let lib = root.join("scripts").join("lib").join("deploy-target.sh");
    if !lib.is_file() { return false; }
    quiet_command("bash")
        .args(["-c", ". \"$1\" && wa_deploy_proven \"$2\" \"$3\"", "proven"])
        .arg(&lib).arg(root).arg(sha)
        .stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null())
        .status().map(|status| status.success()).unwrap_or(false)
}

/// `expected_sha_accepted_at` over the tree a deploy would build. A deploy root that cannot be read is a "no":
/// a hint may say less, but it may not offer a command nobody can show the installer would take.
pub(crate) fn expected_sha_accepted(sha: &str) -> bool {
    deploy_root().is_some_and(|root| expected_sha_accepted_at(&root, sha))
}

/// Select only the configured runtime repository's PRIMARY checkout. No request-supplied path.
/// Revalidate at dispatch; deploy.sh revalidates the source SHA before building and before swapping.
fn canonical_root() -> Result<PathBuf> {
    let record = installed_binary().parent().context("install parent")?.join("runtime-worktree.txt");
    let runtime = PathBuf::from(std::fs::read_to_string(&record).context("configured runtime-worktree missing")?.trim());
    let common = PathBuf::from(git(&runtime, &["rev-parse", "--path-format=absolute", "--git-common-dir"])?);
    let canonical = common.parent().context("canonical git parent")?;
    if canonical.join(".git").is_dir() == false { bail!("runtime shared Git has no canonical primary checkout"); }
    let canonical_common = PathBuf::from(git(canonical, &["rev-parse", "--path-format=absolute", "--git-common-dir"])?);
    if std::fs::canonicalize(&common)? != std::fs::canonicalize(canonical_common)? { bail!("runtime root identity changed"); }
    Ok(canonical.to_path_buf())
}

/// THE SCRIPT A PROTOCOL DEPLOY EXECUTES IS THE PROVEN SHA'S OWN (Fable 30/11, read of d984e5e8b): no unproven code
/// runs with install power. The tip's deploy.sh - a commit that may have landed two minutes ago on reached rows only -
/// is never executed on this path. The sentinel itself resolves a detached worktree pinned at `expected` and returns
/// THAT tree's scripts/deploy.sh, which then also proves the target (scripts/deploy.sh step 0a). A proven build older
/// than deploy-by-proof answers with its own old rule; it is refused here first, by name.
pub(crate) fn canonical_script(expected: &str) -> Result<PathBuf> {
    let script = proven_root(expected)?.join("scripts").join("deploy.sh");
    if !script.is_file() { bail!("proven deploy.sh missing at {}", script.display()); }
    Ok(script)
}

/// The OLD exact-tip rule, kept only for historical verification (`verify_install_inner(.., historical=true)`), whose
/// effects were recorded against the canonical checkout's own path and must be compared against it. It executes no
/// installer.
pub(crate) fn canonical_tip_script(expected: &str) -> Result<PathBuf> {
    let root=canonical_root()?;let canonical=root.as_path();
    if git(canonical, &["symbolic-ref", "--short", "HEAD"])? != "main" { bail!("canonical checkout is not main"); }
    if !git(canonical, &["status", "--porcelain"])?.is_empty() { bail!("canonical checkout is dirty"); }
    if git(canonical, &["rev-parse", "HEAD"])? != expected || git(canonical, &["rev-parse", "origin/main"])? != expected {
        bail!("canonical source is not exact expected pushed origin/main SHA");
    }
    let published = git(canonical, &["ls-remote", "origin", "refs/heads/main"])?;
    if published.split_whitespace().next() != Some(expected) { bail!("remote main does not name expected SHA"); }
    let script = canonical.join("scripts").join("deploy.sh");
    if !script.is_file() { bail!("canonical deploy.sh missing"); }
    Ok(script)
}

/// Does the canonical repository have this commit object? A published tip a few seconds newer than the last fetch is
/// normal at ten landings an hour, and "missing here" must never read as "not an ancestor".
fn have_commit(root: &Path, sha: &str) -> bool {
    git(root, &["cat-file", "-e", &format!("{sha}^{{commit}}")]).is_ok()
}

/// `ancestor` is contained in `descendant`: fetch origin main ONCE when either object is missing, then decide. Only a
/// real non-ancestor is a "no"; an object still missing after the fetch is an error that says so.
fn contains_after_fetch(root: &Path, ancestor: &str, descendant: &str) -> Result<bool> {
    if !have_commit(root, ancestor) || !have_commit(root, descendant) {
        let _ = git(root, &["fetch", "-q", "origin", "main"]);
        for sha in [ancestor, descendant] {
            if !have_commit(root, sha) { bail!("commit {sha} is not in the canonical repository even after fetching origin main"); }
        }
    }
    Ok(git(root, &["merge-base", "--is-ancestor", ancestor, descendant]).is_ok())
}

/// The canonical checkout's facts, then the detached worktree pinned at `expected`: on main, published, clean, and
/// carrying deploy-by-proof (scripts/lib/deploy-target.sh). The pin lives in the canonical repository's own git
/// directory (`wa-factory/proven-pins/<sha12>`) and is reused while it is still exactly `expected` and clean.
pub(crate) fn proven_root(expected: &str) -> Result<PathBuf> {
    if expected.len() != 40 || !expected.bytes().all(|b| b.is_ascii_hexdigit()) { bail!("expected SHA is not a full commit SHA: {expected}"); }
    let root=canonical_root()?;let canonical=root.as_path();
    if git(canonical, &["symbolic-ref", "--short", "HEAD"])? != "main" { bail!("canonical checkout is not main"); }
    if !git(canonical, &["status", "--porcelain"])?.is_empty() { bail!("canonical checkout is dirty"); }
    // WHICH OF THE TWO MOVED (Fable 30/11): the canonical checkout and origin/main differ for a few seconds around every
    // landing. Fetch once, then say which one is behind instead of one sentence for both.
    let mut head = git(canonical, &["rev-parse", "HEAD"])?;
    let mut main = git(canonical, &["rev-parse", "origin/main"])?;
    if head != main {
        let _ = git(canonical, &["fetch", "-q", "origin", "main"]);
        head = git(canonical, &["rev-parse", "HEAD"])?;
        main = git(canonical, &["rev-parse", "origin/main"])?;
    }
    if head != main {
        if git(canonical, &["merge-base", "--is-ancestor", &head, &main]).is_ok() {
            bail!("canonical checkout HEAD {} is behind origin/main {}: origin/main moved and the checkout has not been fast-forwarded yet (a landing in progress)", &head[..12], &main[..12]);
        }
        bail!("canonical checkout HEAD {} is not on origin/main {}: the checkout moved off main", &head[..12], &main[..12]);
    }
    if !contains_after_fetch(canonical, expected, "origin/main")? { bail!("expected SHA is not on origin/main"); }
    // A local tracking ref alone is not proof that this SHA is still published.
    let published = git(canonical, &["ls-remote", "origin", "refs/heads/main"])?;
    let published = published.split_whitespace().next().unwrap_or("").to_string();
    if published.len() != 40 { bail!("remote main could not be read (ls-remote answered {published:?})"); }
    if published != expected && !contains_after_fetch(canonical, expected, &published)? {
        bail!("remote main {} does not contain expected SHA", &published[..12]);
    }
    let common = PathBuf::from(git(canonical, &["rev-parse", "--path-format=absolute", "--git-common-dir"])?);
    let pins = common.join("wa-factory").join("proven-pins");
    let pin = pins.join(&expected[..12]);
    let current = git(&pin, &["rev-parse", "HEAD"]).ok();
    let clean = current.is_some() && git(&pin, &["status", "--porcelain"]).map(|s| s.is_empty()).unwrap_or(false);
    if current.as_deref() != Some(expected) || !clean {
        std::fs::create_dir_all(&pins)?;
        let _ = git(canonical, &["worktree", "remove", "--force", &pin.to_string_lossy()]);
        let _ = std::fs::remove_dir_all(&pin);
        let _ = git(canonical, &["worktree", "prune"]);
        git(canonical, &["worktree", "add", "-q", "--detach", &pin.to_string_lossy(), expected])?;
    }
    if git(&pin, &["rev-parse", "HEAD"])? != expected { bail!("proven pin {} is not at {}", pin.display(), &expected[..12]); }
    if !git(&pin, &["status", "--porcelain"])?.is_empty() { bail!("proven pin {} is dirty", pin.display()); }
    if !pin.join("scripts").join("lib").join("deploy-target.sh").is_file() {
        let newest = newest_supporting(canonical, &common).unwrap_or_else(|| "none known".to_string());
        bail!("proven_build_predates_deploy_by_proof: {} has no scripts/lib/deploy-target.sh, so its own deploy.sh would refuse a commit behind the tip; newest proven that supports it: {newest}", &expected[..12]);
    }
    Ok(pin)
}

/// The newest commit the factory's record proves (artifacts.tsv, "installable by download: yes") that is on origin/main
/// AND carries deploy-by-proof - answered with git alone, so no tip code runs to name it.
fn newest_supporting(canonical: &Path, common: &Path) -> Option<String> {
    let text = std::fs::read_to_string(common.join("wa-factory").join("artifacts.tsv")).ok()?;
    text.lines().rev().filter_map(|line| {
        let fields: Vec<&str> = line.split('\t').collect();
        (fields.len() >= 4 && (fields[1] == "built" || fields[1] == "covered")
            && fields[3].contains("installable by download: yes")).then(|| fields[2].to_string())
    }).find(|sha| git(canonical, &["merge-base", "--is-ancestor", sha, "origin/main"]).is_ok()
        && git(canonical, &["cat-file", "-e", &format!("{sha}:scripts/lib/deploy-target.sh")]).is_ok())
}
