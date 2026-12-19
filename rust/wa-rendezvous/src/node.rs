//! Node identity: an ed25519 keypair that survives restarts.
//!
//! Nodes are bound by **key**, never by address, so rotating IPs and NAT do not
//! matter: a node re-announces on reconnect and is recognised by `node_id`.
use ring::rand::SystemRandom;
use ring::signature::{Ed25519KeyPair, KeyPair, UnparsedPublicKey, ED25519};
use serde_json::json;
use std::path::PathBuf;
use std::time::Duration;

pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

pub fn unhex(text: &str) -> Option<Vec<u8>> {
    let text = text.trim();
    if !text.is_ascii() || text.len() % 2 != 0 {
        return None;
    }
    (0..text.len() / 2)
        .map(|index| u8::from_str_radix(&text[index * 2..index * 2 + 2], 16).ok())
        .collect()
}

fn home() -> String {
    std::env::var("HOME").unwrap_or_else(|_| ".".into())
}

/// Where the relay client leaves its last attach/detach (relay_client.rs, record_link): beside this node's key,
/// so a node whose key is elsewhere (WASM_AGENT_NODE_KEY) keeps its link record with it. lua/core/nodes.lua
/// (M.relay_link) is the one reader and derives the same place.
pub(crate) fn relay_link_path() -> PathBuf {
    key_path().with_file_name("relay-link.json")
}

fn key_path() -> PathBuf {
    if let Ok(path) = std::env::var("WASM_AGENT_NODE_KEY") {
        if !path.is_empty() {
            return PathBuf::from(path);
        }
    }
    PathBuf::from(home()).join(".wasm-agent").join("node.key")
}

/// Cloneable because a node's identity is a VALUE: a test (and the serve lane's config) hands the same
/// identity to several places. The signing key itself is not Clone, so the clone re-derives it from the
/// same pkcs8 bytes - the same key, never a new one.
pub struct Identity {
    pub node_id: String,
    pub public_key: String,
    key: Ed25519KeyPair,
    pkcs8: Vec<u8>,
}

impl Clone for Identity {
    fn clone(&self) -> Identity {
        Identity {
            node_id: self.node_id.clone(),
            public_key: self.public_key.clone(),
            key: Ed25519KeyPair::from_pkcs8(&self.pkcs8).expect("the key derived from these bytes"),
            pkcs8: self.pkcs8.clone(),
        }
    }
}

impl Identity {
    pub fn load() -> Result<Identity, String> {
        Identity::at(key_path())
    }

    /// The same, from a named key file.
    ///
    /// A test keeps its own key in its own directory this way, instead of pointing WASM_AGENT_NODE_KEY
    /// at it: setting a variable mutates the environment every other thread of the test binary reads
    /// through getenv, which is unsound (review r1, item 4).
    pub fn at(path: PathBuf) -> Result<Identity, String> {
        let pkcs8 = match std::fs::read_to_string(&path) {
            Ok(text) => unhex(&text).ok_or("bad_node_key")?,
            Err(_) => {
                let rng = SystemRandom::new();
                let document =
                    Ed25519KeyPair::generate_pkcs8(&rng).map_err(|error| error.to_string())?;
                let bytes = document.as_ref().to_vec();
                if let Some(parent) = path.parent() {
                    wa_host_support::paths::private_dir(parent);
                }
                // Owner-only from the first byte: the key is the node's identity on the network.
                let mut options = std::fs::OpenOptions::new();
                options.write(true).create_new(true);
                #[cfg(unix)]
                {
                    use std::os::unix::fs::OpenOptionsExt;
                    options.mode(0o600);
                }
                use std::io::Write;
                options.open(&path).and_then(|mut file| file.write_all(hex(&bytes).as_bytes()))
                    .map_err(|error| error.to_string())?;
                bytes
            }
        };
        let key = Ed25519KeyPair::from_pkcs8(&pkcs8).map_err(|error| error.to_string())?;
        let public_key = hex(key.public_key().as_ref());
        let digest = ring::digest::digest(&ring::digest::SHA256, key.public_key().as_ref());
        let node_id = hex(digest.as_ref())[..32].to_string();
        Ok(Identity { node_id, public_key, key, pkcs8 })
    }

    pub fn sign(&self, message: &str) -> String {
        hex(self.key.sign(message.as_bytes()).as_ref())
    }
}

/// What this node announces to the rendezvous: its name and its role.
///
/// Mirrors `nodes.node_name()` and `nodes.role()` in Lua, deliberately and line for line,
/// because the rendezvous is what other nodes check. This used to read the environment alone,
/// so a node configured as a guest by its `node.role` file registered as a **master** - and a
/// peer believing that would run master tools for it. Which is to say: on a guest node, this
/// function is the security boundary, not a label.
///
/// Role: the environment, then `<config>/node.role`, then master. Anything that is not `guest`
/// is a master, so a typo cannot quietly demote a node that is in the middle of work.
fn announced_role(config: &str) -> String {
    if crate::binding_runtime::present(){
        return crate::binding_runtime::read().ok().flatten().and_then(|p|p["network_role"].as_str().map(str::to_string)).unwrap_or_else(||"guest".into());
    }
    if std::env::var("WASM_AGENT_MANAGED").as_deref() == Ok("1") {
        return managed_profile().and_then(|p| p["local_role"].as_str().map(str::to_string))
            .filter(|role| role == "master").unwrap_or_else(|| "guest".into());
    }
    let configured = std::env::var("WASM_AGENT_NODE_ROLE")
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .or_else(|| read_trimmed(&format!("{config}/node.role")));
    match configured {
        Some(value) if value.eq_ignore_ascii_case("guest") => "guest".to_string(),
        _ => "master".to_string(),
    }
}

/// Name: what someone set, then the worktree this node runs in (masters only - a guest has no
/// worktree identity), then the environment, then "host". The worktree outranks the environment
/// on purpose: a leftover `WASM_AGENT_NODE_NAME` in a shell profile would otherwise make every
/// node on a machine claim the same name.
fn announced_name(config: &str, role: &str) -> String {
    if let Some(stored) = read_trimmed(&format!("{config}/node.name")) {
        return stored;
    }
    if role == "master" {
        if let Some(directory) = worktree_name() {
            return directory;
        }
    }
    if let Ok(value) = std::env::var("WASM_AGENT_NODE_NAME") {
        let value = value.trim().to_string();
        if !value.is_empty() {
            return value;
        }
    }
    "host".to_string()
}

fn read_trimmed(path: &str) -> Option<String> {
    std::fs::read_to_string(path)
        .ok()
        .map(|text| text.trim().to_string())
        .filter(|text| !text.is_empty())
}

/// The directory name of the checkout this process was started in, or `None` when it cannot be
/// known. A home directory is skipped: `ubuntu` as a node name is noise, and a directory that is
/// not a checkout answers "which checkout am I?" with nothing. Mirrors `nodes.worktree()`.
fn worktree_name() -> Option<String> {
    let cwd = std::env::current_dir().ok()?;
    let normal = |path: &str| path.replace('\\', "/").trim_end_matches('/').to_lowercase();
    if normal(&cwd.to_string_lossy()) == normal(&wa_host_support::paths::resolve_home()) {
        return None;
    }
    let name = cwd.file_name()?.to_string_lossy().to_string();
    if name.is_empty() {
        None
    } else {
        Some(name)
    }
}

/// This node's own name, resolved exactly as it announces itself - someone-set first, then the
/// worktree of a master, then the environment, then "host".
///
/// Exposed for the one caller that needs the same answer outside the heartbeat: the build label's pin
/// filter (rust/wa-host/src/build_info.rs), which must ask whether a pin names THIS node and would
/// otherwise have to re-implement a resolution that is a security boundary on a guest node.
pub fn local_name(config: &str) -> String {
    let role = announced_role(config);
    announced_name(config, &role)
}

/// This node's id, but ONLY if it already has one.
///
/// Identity::load generates and writes a key when the file is missing, which is right for a node
/// starting up and wrong for a caller that is merely composing a label during wa --version: a
/// read-only question must not mint an identity. So the key file is checked first and nothing is
/// written here.
pub fn existing_node_id() -> Option<String> {
    if !key_path().exists() {
        return None;
    }
    Identity::load().ok().map(|identity| identity.node_id)
}

pub fn verify(public_key_hex: &str, message: &str, signature_hex: &str) -> bool {
    let (Some(public), Some(signature)) = (unhex(public_key_hex), unhex(signature_hex)) else {
        return false;
    };
    UnparsedPublicKey::new(&ED25519, public)
        .verify(message.as_bytes(), &signature)
        .is_ok()
}

fn managed_profile() -> Option<serde_json::Value> {
    let text = std::fs::read_to_string(format!("{}/.wasm-agent/enrollment.json", wa_host_support::paths::resolve_home())).ok()?;
    let p: serde_json::Value = serde_json::from_str(&text).ok()?;
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).ok()?.as_secs();
    if p["schema"].as_u64() == Some(1) && p["active"].as_bool() == Some(true)
        && p["expires_at"].as_u64().unwrap_or(0) > now {
        Some(p)
    } else { None }
}

/// Revocation/expiry also pauses outbound polling. In-flight jobs still face the Lua gate.
pub fn network_active() -> bool {
    if crate::binding_runtime::present(){return false;} // the leased bound transport owns announcement/polling
    std::env::var("WASM_AGENT_MANAGED").as_deref() != Ok("1") || managed_profile().is_some()
}

/// The canonical string a node signs when announcing itself. It covers the name and the endpoints,
/// not only the id and time: an unsigned endpoint could be swapped in a replayed heartbeat to point
/// every peer's direct calls at someone else. The role is not signed because the rendezvous never
/// takes it from the node. `v2` is in the message so an old signer fails closed (`bad_signature`).
pub fn announcement(node_id: &str, ts: u64, name: &str, endpoints: &serde_json::Value) -> String {
    let endpoints = serde_json::to_string(endpoints).unwrap_or_else(|_| "[]".into());
    format!("v2|{node_id}|{ts}|{name}|{endpoints}")
}

/// Register once and then heartbeat, in the background. Outbound only, so no
/// inbound port or NAT traversal is required.
pub fn spawn_heartbeat(url: String) {
    std::thread::spawn(move || {
        let identity = match Identity::load() {
            Ok(identity) => identity,
            Err(error) => {
                eprintln!("[rendezvous] identity unavailable: {error}");
                return;
            }
        };
        let endpoint = std::env::var("WASM_AGENT_ENDPOINT").unwrap_or_default();
        // Resolved exactly as the Lua core resolves them, because the rendezvous is what other
        // nodes check. A node that is a guest locally and a master remotely is how a guest gets
        // master tools from a peer, and the announcement below is the only place that decides.
        let config = format!("{}/.wasm-agent", wa_host_support::paths::resolve_home());
        let mut registered = false;
        loop {
            if !network_active() {
                std::thread::sleep(Duration::from_secs(2));
                continue;
            }
            let role = announced_role(&config);
            let name = announced_name(&config, &role);
            let ts = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|duration| duration.as_secs())
                .unwrap_or(0);
            let endpoints = json!(if endpoint.is_empty() { vec![] } else { vec![endpoint.clone()] });
            let message = announcement(&identity.node_id, ts, &name, &endpoints);
            let resources = wa_host_support::system_resources::sample();
            let payload = json!({
                "node_id": identity.node_id,
                "public_key": identity.public_key,
                "name": name,
                "role": role,
                "endpoints": endpoints,
                "resources": resources,
                "ts": ts,
                "signature": identity.sign(&message),
            })
            .to_string();
            let path = if registered { "heartbeat" } else { "register" };
            let target = format!("{}/{}", url.trim_end_matches('/'), path);
            // Registration and heartbeats trust the machine's anchors (SSL_CERT_FILE /
            // SSL_CERT_DIR, read by wa-tls): a rendezvous behind a private CA must be reachable, and
            // a bundle named there that cannot be read is said out loud once a minute rather than
            // silently ignored for an hour of unanswered heartbeats.
            let agent: ureq::Agent = match rendezvous_agent(&target) {
                Ok(agent) => agent,
                Err(error) => {
                    eprintln!("[rendezvous] {path} not sent: {error}");
                    std::thread::sleep(Duration::from_secs(60));
                    continue;
                }
            };
            match agent
                .post(&target)
                .header("Content-Type", "application/json")
                .send(payload.as_bytes())
            {
                Ok(response) if response.status().as_u16() == 200 => {
                    if !registered {
                        eprintln!("[rendezvous] registered {} at {url}", &identity.node_id[..8]);
                        registered = true;
                    }
                }
                Ok(response) => eprintln!("[rendezvous] {path} -> {}", response.status().as_u16()),
                Err(error) => eprintln!("[rendezvous] {path} failed: {error}"),
            }
            std::thread::sleep(Duration::from_secs(60));
        }
    });
}

/// The agent one registration or heartbeat uses: this machine's anchors, bounded by nothing else.
fn rendezvous_agent(url: &str) -> Result<ureq::Agent, String> {
    let mut builder = ureq::Agent::config_builder().http_status_as_error(false);
    // A plain http:// rendezvous consults no anchor: a bundle the machine cannot read must not stop a
    // node registering with one (review r1, item 7).
    if wa_tls::is_tls(url) {
        builder = builder
            .tls_config(wa_tls::tls_config().map_err(|error| format!("tls_anchors_unavailable:{error}"))?);
    }
    Ok(builder.build().into())
}

/// Milliseconds since the epoch, on one clock for every log line in this crate.
pub fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_millis() as u64)
        .unwrap_or(0)
}

/// `2026-11-10T15:16:04.512Z`. A log line is read by a human at the moment it matters, so it names
/// the instant instead of an epoch nobody converts by hand. No chrono and no locale: the same answer
/// on every host, UTC always, so two nodes' logs line up.
pub fn iso8601(ms: u64) -> String {
    let seconds = ms / 1000;
    let (days, rest) = (seconds / 86_400, seconds % 86_400);
    let (year, month, day) = civil_from_days(days as i64);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{:03}Z",
        rest / 3600,
        (rest % 3600) / 60,
        rest % 60,
        ms % 1000
    )
}

/// Howard Hinnant's `civil_from_days`: days since 1970-01-01 to a proleptic Gregorian date.
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let shifted = days + 719_468;
    let era = if shifted >= 0 { shifted } else { shifted - 146_096 } / 146_097;
    let day_of_era = (shifted - era * 146_097) as u64; // [0, 146096]
    let year_of_era = (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let year = year_of_era as i64 + era * 400;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let mp = (5 * day_of_year + 2) / 153;
    let day = (day_of_year - (153 * mp + 2) / 5 + 1) as u32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (year + if month <= 2 { 1 } else { 0 }, month, day)
}

#[cfg(test)]
mod time_tests {
    use super::iso8601;

    #[test]
    fn an_instant_reads_as_utc_iso() {
        assert_eq!(iso8601(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(iso8601(1_700_000_000_123), "2023-11-14T22:13:20.123Z");
        assert_eq!(iso8601(951_782_400_000), "2000-02-29T00:00:00.000Z", "a leap day");
        assert_eq!(iso8601(1_798_761_600_000), "2027-01-01T00:00:00.000Z");
    }
}
