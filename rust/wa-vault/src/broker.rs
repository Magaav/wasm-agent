//! Private in-process broker adapter. No command, endpoint, or stdout value channel.
//! One sealed snapshot binds routing metadata and credentials. The release seed is a
//! separate sign-only entry committed in the same document, never in the snapshot.
use crate::fleet::Roster;
use crate::fleet_sync::{self, NodeKey};
use crate::{bad, hex, Actor, FileStore, Kind, Vault, VaultOptions};
use serde_json::{json, Value};
use std::{path::PathBuf, sync::Arc};
use zeroize::Zeroizing;

const STATE: &str = "broker/v1";
const LOCAL: &str = "broker/providers-v1";
const SIGNER: &str = "broker/release-signing";
const MCP_STORE: &str = "_mcp";
const LIMIT: usize = 4 << 20;

// Old binaries know nothing of guard(). They must not be able to reveal any
// entry using the ordinary secret domain, even when pointed at a new document.
pub(super) fn domain(name: &str) -> &'static str {
    if matches!(name, STATE | LOCAL | SIGNER) {
        "vault-broker-v1"
    } else {
        crate::ENTRY_DOMAIN
    }
}

pub(super) fn guard(name: &str) -> crate::Result<()> {
    if matches!(name, STATE | LOCAL | SIGNER) {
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

fn rand_hex(bytes: usize) -> Result<String, String> {
    use ring::rand::{SecureRandom, SystemRandom};
    let mut buf = vec![0u8; bytes];
    SystemRandom::new().fill(&mut buf).map_err(|_| "random_unavailable".to_string())?;
    Ok(hex::encode(&buf))
}

fn valid_mcp_name(name: &str) -> bool {
    let mut chars = name.chars();
    match chars.next() {
        Some(c) if c.is_ascii_alphanumeric() => {}
        _ => return false,
    }
    name.len() <= 64 && chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '-'))
}

fn mcp_upstream(text: &str) -> Result<String, String> {
    if text.is_empty() || text.len() > 2048 || !text.bytes().all(|b| b > 0x20 && b < 0x7f) {
        return Err("bad_upstream".into());
    }
    let (scheme, rest) = text.split_once("://").ok_or("bad_upstream")?;
    if scheme != "https" && scheme != "http" {
        return Err("bad_upstream".into());
    }
    if rest.contains('@') || rest.contains('?') || rest.contains('#') || rest.contains("\\") || rest.contains('%') {
        return Err("bad_upstream".into());
    }
    let (authority, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, ""),
    };
    if authority.is_empty() || path.contains("//") || path.split('/').any(|s| s == "." || s == "..") {
        return Err("bad_upstream".into());
    }
    if scheme == "http" {
        let host = authority.split(':').next().unwrap_or("");
        if !matches!(host, "127.0.0.1" | "localhost" | "[::1]") {
            return Err("bad_upstream".into());
        }
    }
    Ok(format!("{}://{}{}", scheme, authority, path.trim_end_matches('/')))
}

// A node receiving a share need not host the HTTP broker. Never mint an admin
// identity for it, or treat a missing snapshot beside a signer as a new vault.
fn operator_state(vault: &Vault) -> Result<(&'static str, Value), String> {
    let name = if vault.get_meta(STATE).is_some() || vault.get_meta(SIGNER).is_some() {
        STATE
    } else {
        LOCAL
    };
    if name == LOCAL && vault.get_meta(LOCAL).is_none() {
        return Ok((LOCAL, json!({"meta": {}, "values": {}})));
    }
    let entry = vault.doc.entries.get(name).ok_or_else(|| "broker_missing".to_string())?;
    let bytes = vault.unseal(name, entry)?;
    let state = serde_json::from_slice(&bytes).map_err(|_| "broker_corrupt".to_string())?;
    Ok((name, state))
}

fn save_operator_state(vault: &mut Vault, name: &str, state: Value, actor: &Actor) -> Result<(), String> {
    if vault.get_meta(SIGNER).is_some() || !state["meta"]["release-signing"].is_null() {
        if hex::encode(&vault.public_key(SIGNER)?)
            != text(&state["meta"]["release-signing"], "public_key")?
        {
            return Err("broker_signer".into());
        }
    }
    let bytes = Zeroizing::new(serde_json::to_vec(&state).map_err(|_| "broker_encode".to_string())?);
    if bytes.len() > LIMIT {
        return Err("broker_size".into());
    }
    let meta = vault.stage_entry(name, Kind::Secret, &bytes, actor)?;
    let version = meta.version;
    if let Some(entry) = vault.doc.entries.get_mut(name) {
        entry.versions.retain(|v| v.version == version);
    }
    vault.commit("broker-provider-import", actor, name, version, "ok")?;
    Ok(())
}

/// Operator-visible provider credentials in the one vault (names/metadata only, never values).
pub fn provider_list(vault: &Vault) -> Result<Vec<Value>, String> {
    let (_, state) = operator_state(vault)?;
    let meta = &state["meta"];
    let values = state["values"].as_object().ok_or_else(|| "broker_values".to_string())?;
    let mut out = Vec::new();
    for provider in ["opencode-go", "anthropic-api"] {
        let item = &meta[provider];
        out.push(json!({
            "name": provider,
            "kind": "provider",
            "present": values.contains_key(&format!("{provider}.key")),
            "configured": item["configured"],
            "enabled": item["enabled"],
            "set_at": item["set_at"],
            "generation": item["generation"],
        }));
    }
    if let Some(entries) = meta[MCP_STORE].as_object() {
        for (name, item) in entries {
            let generation = item["generation"].as_u64().unwrap_or(0);
            let present = values.contains_key(&format!("mcp-{name}.{generation}.key"));
            out.push(json!({
                "name": format!("mcp:{name}"),
                "kind": "mcp",
                "present": present,
                "set_at": item["set_at"],
                "generation": item["generation"],
                "upstream_host": item["upstream"].as_str().and_then(|u| u.split_once("://").map(|(_, r)| r.split('/').next().unwrap_or(""))),
            }));
        }
    }
    Ok(out)
}

/// Seal one selected provider credential for a roster node. Never returns a value.
pub fn provider_share(
    vault: &mut Vault,
    roster: &Roster,
    me: Result<NodeKey, String>,
    selector: &str,
    peer: &str,
    actor: &Actor,
    now_ms: i64,
) -> Result<Value, String> {
    let (_, state) = operator_state(vault)?;
    let payload = if selector == "opencode-go" || selector == "anthropic-api" {
        let value = state["values"][format!("{selector}.key")]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| format!("provider_credential_absent:{selector}"))?;
        json!({"selector": selector, "kind": "provider", "provider": selector, "value": value, "enabled": true})
    } else if let Some(name) = selector.strip_prefix("mcp:") {
        if !valid_mcp_name(name) {
            return Err("bad_name".into());
        }
        let item = &state["meta"][MCP_STORE][name];
        if !item.is_object() {
            return Err(format!("provider_credential_absent:{selector}"));
        }
        let generation = item["generation"].as_u64().ok_or_else(|| "vault_store_corrupt".to_string())?;
        let value = state["values"][format!("mcp-{name}.{generation}.key")]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| format!("provider_credential_absent:{selector}"))?;
        json!({
            "selector": selector, "kind": "mcp", "name": name, "value": value,
            "upstream": item["upstream"], "header": item["header"], "prefix": item["prefix"]
        })
    } else {
        return Err(format!("provider_not_shareable:{selector}"));
    };
    let bytes = Zeroizing::new(serde_json::to_vec(&payload).map_err(|_| "bundle_encode".to_string())?);
    let bundle = fleet_sync::provider_seal(vault, roster, me, selector, peer, &bytes, actor, now_ms)?;
    vault.note("provider-share", actor, &format!("{selector}>{peer}"), 0, "ok")?;
    serde_json::to_value(bundle).map_err(|_| "bundle_encode".to_string())
}

/// Verify and import a provider share bundle into this vault. Never prints values.
pub fn provider_import(
    vault: &mut Vault,
    roster: &Roster,
    me: Result<NodeKey, String>,
    text_body: &str,
    from: &str,
    actor: &Actor,
    now_ms: i64,
) -> Result<String, String> {
    let (bundle, plain) = fleet_sync::provider_open(roster, me, text_body, from)?;
    let payload: Value = serde_json::from_slice(&plain).map_err(|_| "bundle_tampered:payload".to_string())?;
    let selector = payload["selector"].as_str().ok_or_else(|| "bundle_tampered:selector".to_string())?;
    let value = payload["value"].as_str().filter(|s| !s.is_empty()).ok_or_else(|| "bundle_tampered:value".to_string())?;
    let (snapshot, mut state) = operator_state(vault)?;
    let last = state["meta"]["_provider_imports"][selector].as_i64().unwrap_or(-1);
    if last >= bundle.at {
        return Err(format!("provider_share_superseded:{selector} (already imported at {last})"));
    }
    let generation = rand_hex(16)?;
    match payload["kind"].as_str() {
        Some("provider") => {
            let provider = payload["provider"].as_str().ok_or_else(|| "bundle_tampered:provider".to_string())?;
            if provider != selector || !matches!(provider, "opencode-go" | "anthropic-api") {
                return Err("provider_not_shareable".into());
            }
            state["values"][format!("{provider}.key")] = json!(value);
            state["meta"][provider] = json!({"configured": true, "enabled": true, "set_at": now_ms, "generation": generation});
        }
        Some("mcp") => {
            let name = payload["name"].as_str().ok_or_else(|| "bundle_tampered:name".to_string())?;
            if !valid_mcp_name(name) || selector != format!("mcp:{name}") {
                return Err("bad_name".into());
            }
            let upstream = mcp_upstream(payload["upstream"].as_str().ok_or_else(|| "bundle_tampered:upstream".to_string())?)?;
            let header = payload["header"].as_str().unwrap_or("Authorization").to_string();
            let prefix = payload["prefix"].as_str().unwrap_or("").to_string();
            if header.is_empty() || header.len() > 64 || !header.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
                || prefix.len() > 64 || !prefix.bytes().all(|b| b > 0x20 && b < 0x7f)
            {
                return Err("bad_binding".into());
            }
            let old = state["meta"][MCP_STORE][name]["generation"].as_u64().unwrap_or(0);
            if old > 0 {
                if let Some(values) = state["values"].as_object_mut() {
                    values.remove(&format!("mcp-{name}.{old}.key"));
                }
            }
            let new_generation = old + 1;
            state["values"][format!("mcp-{name}.{new_generation}.key")] = json!(value);
            state["meta"][MCP_STORE][name] = json!({
                "upstream": upstream, "header": header, "prefix": prefix,
                "set_at": now_ms, "generation": new_generation
            });
        }
        _ => return Err("bundle_unreadable:kind".into()),
    }
    state["meta"]["_provider_imports"][selector] = json!(bundle.at);
    save_operator_state(vault, snapshot, state, actor)?;
    vault.note("provider-import", actor, &format!("{selector}<{}", bundle.from), 0, "ok")?;
    Ok(format!("{selector}: imported from {} into this vault", bundle.from))
}

pub fn dispatch(req: Value) -> Result<Value, String> {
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

#[cfg(feature = "go-chat")]
mod chat;
#[cfg(feature = "go-chat")]
pub(crate) use chat::{forward,go_chat};
