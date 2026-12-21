//! Private in-process broker adapter. No command, endpoint, or stdout value channel.
//! One sealed snapshot binds routing metadata and credentials. The release seed is a
//! separate sign-only entry committed in the same document, never in the snapshot.
use crate::{bad, hex, Actor, FileStore, Kind, Vault, VaultOptions};
use serde_json::{json, Value};
use std::{path::PathBuf, sync::Arc};
use zeroize::Zeroizing;

const STATE: &str = "broker/v1";
const SIGNER: &str = "broker/release-signing";
const LIMIT: usize = 4 << 20;

// Old binaries know nothing of guard(). They must not be able to reveal either
// entry using the ordinary secret domain, even when pointed at a new document.
pub(super) fn domain(name: &str) -> &'static str {
    if matches!(name, STATE | SIGNER) {
        "vault-broker-v1"
    } else {
        crate::ENTRY_DOMAIN
    }
}

pub(super) fn guard(name: &str) -> crate::Result<()> {
    if matches!(name, STATE | SIGNER) {
        return bad("vault_broker_reserved");
    }
    Ok(())
}

fn open(dir: PathBuf) -> Result<Vault, String> {
    if !dir.is_absolute() || !dir.is_dir() {
        return Err("vault_directory".into());
    }
    let store = FileStore::exclusive(dir.clone())?;
    let keys = wa_keystore::Keystore::open(&wa_keystore::Options::from_env(&dir))
        .map_err(|_| "vault_locked")?;
    if !keys.status().root || !keys.slots().iter().any(|s| s.kind.durable()) {
        return Err("vault_durable_slot_required".into());
    }
    let vault = Vault::open(
        Box::new(Arc::new(keys).for_namespace("vault")),
        Box::new(store),
        VaultOptions::default(),
    )?;
    vault.verify_audit().map_err(|_| "vault_audit")?;
    Ok(vault)
}

fn text<'a>(v: &'a Value, key: &str) -> Result<&'a str, String> {
    v[key]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "broker_field".into())
}

// Mask decoded strings, not serialized JSON (a credential may be escaped).
// Reject matches in field names, routing and headers rather than changing their meaning.
fn scrub(value: &mut Value, secrets: &[&str], editable: bool) -> Result<(), String> {
    let sensitive = |s: &str| secrets.iter().any(|secret| s.contains(secret));
    match value {
        Value::Object(map) => {
            for (key, child) in map {
                if sensitive(key) {
                    return Err("broker_sensitive_field".into());
                }
                scrub(child, secrets, editable)?;
            }
        }
        Value::Array(items) => {
            for child in items {
                scrub(child, secrets, editable)?;
            }
        }
        Value::String(s) if sensitive(s) => {
            if !editable {
                return Err("broker_sensitive_route".into());
            }
            // A whole-field replacement also covers overlapping literals.
            *s = "[...masked]".to_owned();
            if sensitive(s) {
                return Err("broker_marker_collision".into());
            }
        }
        Value::Number(n) if sensitive(&n.to_string()) => {
            return Err("broker_sensitive_number".into())
        }
        _ => (),
    }
    Ok(())
}

fn dispatch(req: Value) -> Result<Value, String> {
    let mut vault = open(PathBuf::from(text(&req, "dir")?))?;
    let action = text(&req, "op")?;
    let admin = text(&req, "admin")?;
    if admin.len() < 24 {
        return Err("broker_admin".into());
    }
    let id = text(&req, "id")?;
    let actor = Actor::Kernel;
    let mut version = 0;
    let mut state = Value::Null;
    if let Some(entry) = vault.doc.entries.get(STATE) {
        version = entry.meta.version;
        let bytes = vault.unseal(STATE, entry)?;
        state = serde_json::from_slice(&bytes).map_err(|_| "broker_corrupt")?;
        if text(&state, "admin")? != admin || text(&state["meta"], "_vault_id")? != id {
            return Err("broker_identity".into());
        }
    } else if action != "import" || vault.get_meta(SIGNER).is_some() {
        return Err("broker_missing".into());
    }
    let mut names = Vec::new();
    let mut reply = Value::Null;
    let mut audit = true;
    match action {
        "import" | "commit" => {
            let mut next = json!({"admin":admin,"meta":req["meta"],"values":state["values"]});
            if text(&next["meta"], "_vault_id")? != id {
                return Err("broker_identity".into());
            }
            if action == "import" {
                next["values"] = json!({});
            } else if req["version"].as_u64() != Some(version as u64)
                || next["meta"]["release-signing"]["public_key"]
                    != state["meta"]["release-signing"]["public_key"]
            {
                return Err("broker_changed".into());
            }
            for (k, v) in req["changes"].as_object().ok_or("broker_changes")? {
                if v.is_null() {
                    next["values"]
                        .as_object_mut()
                        .ok_or("broker_values")?
                        .remove(k);
                } else {
                    next["values"][k] = v.clone();
                }
            }
            let bytes = Zeroizing::new(serde_json::to_vec(&next).map_err(|_| "broker_encode")?);
            if bytes.len() > LIMIT {
                return Err("broker_size".into());
            }
            if action == "import" && version != 0 {
                if !req["seed"].is_null() {
                    let seed =
                        Zeroizing::new(hex::decode(text(&req, "seed")?).ok_or("broker_seed")?);
                    if !vault.value_matches(SIGNER, &seed) {
                        return Err("broker_conflict".into());
                    }
                }
                if next != state {
                    return Err("broker_conflict".into());
                }
            } else {
                if action == "import" && !next["meta"]["release-signing"].is_null() {
                    let seed =
                        Zeroizing::new(hex::decode(text(&req, "seed")?).ok_or("broker_seed")?);
                    if seed.len() != 32
                        || next["meta"]["release-signing"]["backup_taken"] != true
                        || hex::encode(&crate::ed25519_public(&seed)?)
                            != text(&next["meta"]["release-signing"], "public_key")?
                    {
                        return Err("broker_signer".into());
                    }
                    vault.stage_entry(SIGNER, Kind::Ed25519, &seed, &actor)?;
                }
                version = vault
                    .stage_entry(STATE, Kind::Secret, &bytes, &actor)?
                    .version;
                // The whole snapshot can be large. Never retain revoked tokens in
                // seven days of copies on every status-counter or metadata update.
                if let Some(entry) = vault.doc.entries.get_mut(STATE) {
                    entry.versions.retain(|v| v.version == version);
                }
                state = next;
            }
        }
        "status" => {
            reply = state["meta"].clone();
            names.extend(
                state["values"]
                    .as_object()
                    .ok_or("broker_values")?
                    .keys()
                    .cloned(),
            );
        }
        "outbound" => {
            if req["version"].as_u64() != Some(version as u64) {
                return Err("broker_changed".into());
            }
            let mut secrets = vec![admin];
            for value in state["values"].as_object().ok_or("broker_values")?.values() {
                if let Some(token) = value.as_str().filter(|s| !s.is_empty()) {
                    secrets.push(token);
                } else {
                    secrets.extend([text(value, "access")?, text(value, "refresh")?]);
                }
            }
            scrub(&mut req["route"].clone(), &secrets, false)?;
            reply = req["body"].clone();
            scrub(&mut reply, &secrets, true)?;
        }
        "use" => {
            if req["version"].as_u64() != Some(version as u64) {
                return Err("broker_changed".into());
            }
            reply = state["values"][text(&req, "key")?].clone();
        }
        "sign" => {
            let digest = hex::decode(text(&req, "digest")?)
                .filter(|d| d.len() == 32)
                .ok_or("broker_digest")?;
            reply = json!(hex::encode(&vault.sign_inner(SIGNER, &actor, &digest)?));
            audit = false;
        }
        _ => return Err("broker_action".into()),
    }
    if vault.get_meta(SIGNER).is_some() || !state["meta"]["release-signing"].is_null() {
        if hex::encode(&vault.public_key(SIGNER)?)
            != text(&state["meta"]["release-signing"], "public_key")?
        {
            return Err("broker_signer".into());
        }
    }
    if audit {
        vault.commit(&format!("broker-{action}"), &actor, STATE, version, "ok")?;
    }
    Ok(json!({"version":version,"result":reply,"names":names}))
}

/// Private ABI for the trusted HTTP process. Returns zero on any refusal.
/// # Safety
/// `src` points to `len` readable bytes and `dst` to `cap` writable bytes;
/// buffers must be disjoint and live for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn wa_vault_broker_v1(
    src: *const u8,
    len: usize,
    dst: *mut u8,
    cap: usize,
) -> usize {
    if src.is_null() || dst.is_null() || len > 2 * LIMIT {
        return 0;
    }
    std::panic::catch_unwind(|| {
        let bytes = unsafe { std::slice::from_raw_parts(src, len) };
        let request = serde_json::from_slice(bytes).ok()?;
        let response = Zeroizing::new(serde_json::to_vec(&dispatch(request).ok()?).ok()?);
        if response.len() > cap {
            return None;
        }
        unsafe { std::ptr::copy_nonoverlapping(response.as_ptr(), dst, response.len()) };
        Some(response.len())
    })
    .ok()
    .flatten()
    .unwrap_or(0)
}
