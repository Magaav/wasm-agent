//! Fleet SSH recovery: one recovery keypair per target node, generated inside the vault, used only by
//! reference (`wa ssh <node>`, see [`crate::ssh`]). docs/VAULT.md "Fleet SSH recovery" is the design.
//!
//! Operator policy (14/12): every master reaches every other master and every guest; a guest reaches
//! nothing by default and is never a member of the collective vault. So:
//!
//! * the **role** of this node and of every target comes from the roster `wa nodes --json` answers (the
//!   rendezvous-verified role, the same source `wa nodes` prints) - never from a flag of this command.
//!   What moves a secret between masters (`share`/`import`) takes roles and keys from the fleet-key-signed
//!   mesh roster instead and refuses where the rendezvous disagrees with it ([`Roster::read_signed`]);
//! * `ssh/<node>` holds the private half(s) (an OpenSSH `ssh-mldsa44-ed25519` key when this host's
//!   ssh-keygen makes one, and always an `ssh-ed25519` key so a target whose sshd lacks PQ signatures
//!   still works and can rotate to PQ later without re-enrolling). The value is a sealed entry like any
//!   other: nothing in this module prints, logs or returns it;
//! * `fleet/registry` (sealed too, so an edit of the file is an AEAD failure, not a new grant) holds the
//!   non-secret record: endpoint, role, KEX policy, key types, fingerprints, the pinned host key, who
//!   enrolled it, which masters hold it, and the per-guest grants.
//!
//! Master-to-master sync of fleet entries is [`crate::fleet_sync`]: `share --to <master>` seals one
//! entry for one verified master, `import` re-seals it there; a guest is refused by name
//! (`guest_not_vault_member`). The authorized_keys line keeps `by:<enrolling master>`, so revoking that
//! line on the target revokes every master's copy at once.
use std::collections::BTreeMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use zeroize::Zeroizing;

use crate::{Actor, Kind, Vault};

/// The sealed, non-secret registry of fleet records and grants.
pub const REGISTRY_ENTRY: &str = "fleet/registry";
/// The marker every authorized_keys line this module prints carries.
pub const MARK: &str = "wa-fleet-recovery";
pub const PQ_KEY: &str = "ssh-mldsa44-ed25519";
pub const CLASSICAL_KEY: &str = "ssh-ed25519";
/// The pinned post-quantum key exchanges (hybrid ML-KEM, then the two sntrup761 names).
pub const PQ_KEX: [&str; 3] = ["mlkem768x25519-sha256", "sntrup761x25519-sha512", "sntrup761x25519-sha512@openssh.com"];
/// Appended only for an entry enrolled with `--allow-classical-kex`.
pub const CLASSICAL_KEX: &str = "curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256,ecdh-sha2-nistp384,ecdh-sha2-nistp521,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512,diffie-hellman-group14-sha256";
/// Which program answers the roster. Unset: `wa` (the node binary sets it to itself).
pub const NODES_BIN_ENV: &str = "WA_FLEET_NODES_BIN";

pub const AUTH_PQ: &str = "pq";
pub const AUTH_CLASSICAL_TARGET: &str = "classical (target sshd lacks PQ signatures)";
pub const AUTH_CLASSICAL_LOCAL: &str = "classical (local ssh-keygen lacks PQ keys)";
pub const AUTH_UNPROBED: &str = "unprobed (target unreachable at enrollment; PQ key offered first)";

#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Registry {
    #[serde(default)]
    pub nodes: BTreeMap<String, Record>,
    #[serde(default)]
    pub grants: Vec<Grant>,
    /// Per target, the `at` (ms) of the latest revocation a master sent: an older share is refused.
    #[serde(default)]
    pub revoked: BTreeMap<String, i64>,
    /// Per master, the ML-KEM-768 public key it exported (`fleet pq-key`) and this node pinned
    /// (`fleet pq-pin`): what a `share --to` it encapsulates to, beside its roster X25519 key.
    #[serde(default)]
    pub pq_keys: BTreeMap<String, PqPin>,
    /// Highest accepted string share per entry; survives deletion of the replica.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub string_imports: BTreeMap<String, i64>,
}

/// A pinned receiver ML-KEM-768 key: valid only while the roster still carries `node_key` for it.
#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct PqPin {
    pub node_key: String,
    pub mlkem768: String,
    pub fingerprint: String,
    pub at: i64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Record {
    pub role: String,
    pub host: String,
    pub user: String,
    pub port: u16,
    pub allow_classical_kex: bool,
    pub keys: Vec<PublicKey>,
    pub auth: String,
    /// `<type> <base64>` of the target's host key, empty until pinned.
    #[serde(default)]
    pub host_key: String,
    #[serde(default)]
    pub host_key_fingerprint: String,
    #[serde(default)]
    pub probe: String,
    pub enrolled_at: i64,
    pub enrolled_by: String,
    #[serde(default)]
    pub held_by: Vec<String>,
    /// `fleet` (a master's collective entry) or `grant:<guest>` (a guest's granted entry).
    #[serde(default)]
    pub scope: String,
    /// The master this copy was imported from (`fleet import`); empty for an entry enrolled here.
    #[serde(default)]
    pub synced_from: String,
    /// The bundle's `at` (ms) for an imported copy.
    #[serde(default)]
    pub synced_at: i64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct PublicKey {
    pub key_type: String,
    pub fingerprint: String,
    /// The authorized_keys line (public half + marker comment).
    pub line: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Grant {
    pub guest: String,
    pub target: String,
    pub granted_at: i64,
    pub granted_by: String,
}

impl Registry {
    pub fn granted(&self, guest: &str, target: &str) -> bool {
        self.grants.iter().any(|grant| grant.guest == guest && grant.target == target)
    }
}

pub fn entry_name(node: &str) -> String {
    format!("ssh/{node}")
}

pub fn valid_node(name: &str) -> Result<(), String> {
    if name.is_empty()
        || name.len() > 48
        || !name.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.'))
    {
        return Err(format!("node_name_invalid:{name}"));
    }
    Ok(())
}

fn valid_endpoint(host: &str, user: &str) -> Result<(), String> {
    let ok = |text: &str| {
        !text.is_empty()
            && !text.starts_with('-')
            && text.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b':'))
    };
    if !ok(host) {
        return Err("endpoint_host_invalid".to_string());
    }
    if !ok(user) || user.contains(':') {
        return Err("endpoint_user_invalid".to_string());
    }
    Ok(())
}

pub fn load(vault: &mut Vault) -> Result<Registry, String> {
    if vault.get_meta(REGISTRY_ENTRY).is_none() {
        return Ok(Registry::default());
    }
    let bytes = vault.use_by_ref(REGISTRY_ENTRY, &Actor::Kernel)?;
    serde_json::from_slice(&bytes).map_err(|_| "fleet_registry_unreadable".to_string())
}

pub fn save(vault: &mut Vault, registry: &Registry, actor: &Actor) -> Result<(), String> {
    let bytes = serde_json::to_vec(registry).map_err(|_| "fleet_registry_encode".to_string())?;
    vault.set(REGISTRY_ENTRY, Kind::Secret, &bytes, actor)?;
    Ok(())
}

/// This node and its peers, with their roles, as `wa nodes --json` reports them ([`Roster::read`]) or, for
/// anything that moves a secret, as the fleet-key-signed mesh roster confirms them
/// ([`Roster::read_signed`]).
#[derive(Clone, Debug, Default)]
pub struct Roster {
    pub local_name: String,
    pub local_role: String,
    pub roles: BTreeMap<String, String>,
    /// Each peer's mesh identity (ed25519 public key, hex) as the roster carries it.
    pub keys: BTreeMap<String, String>,
    /// True only for a roster whose roles and keys come from the signed mesh roster
    /// ([`Roster::overlay_signed`]). `wa nodes --json` alone is the rendezvous' unsigned answer.
    pub signed: bool,
    /// Per node, why the rendezvous and the signed roster disagree about it (key, role, absence,
    /// revocation). A node listed here is never a share recipient or an accepted sender.
    pub conflicts: BTreeMap<String, String>,
}

/// The highest mesh-roster level a master (a vault member) sits at. The signed roster carries levels,
/// not roles; docs/MESH.md section 1 puts "a guest or a throwaway at 2 or below", so 0 and 1 are masters.
pub const MASTER_MAX_LEVEL: u8 = 1;
/// The policy file whose `mesh.roster_key` pins the fleet key (the same variable wa-mesh reads).
pub const POLICY_ENV: &str = "WA_GRANT_POLICY";
/// The signed roster file, when it is not `<config>/mesh-roster.json` (the same variable wa-mesh reads).
pub const MESH_ROSTER_ENV: &str = "WASM_AGENT_MESH_ROSTER";

/// ed25519 verify for [`wa_mesh_core::Roster::verify`], with ring (already this crate's signer).
struct RingVerify;

impl wa_mesh_core::Crypto for RingVerify {
    fn verify_ed25519(&self, public_key_hex: &str, message: &[u8], signature_hex: &str) -> bool {
        match (crate::hex::decode(public_key_hex), crate::hex::decode(signature_hex)) {
            (Some(public), Some(signature)) if public.len() == 32 => {
                ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, public).verify(message, &signature).is_ok()
            }
            _ => false,
        }
    }
}

fn env_path(name: &str) -> Option<PathBuf> {
    std::env::var(name).ok().map(|value| value.trim().to_string()).filter(|value| !value.is_empty()).map(PathBuf::from)
}

/// This node's signed mesh roster, verified against the fleet key its own `policy.json` pins
/// (docs/MESH.md section 1; paths resolved as `wa_mesh::host_call::Paths` resolves them). No pin or no
/// roster is `roster_unsigned`; a roster that does not verify is `roster_unverified:<why>`.
pub fn read_signed_roster(now_s: u64) -> Result<wa_mesh_core::Roster, String> {
    let config = wa_host_support::paths::state_root();
    let policy_path = env_path(POLICY_ENV).unwrap_or_else(|| config.join("policy.json"));
    let policy = match std::fs::read_to_string(&policy_path) {
        Ok(text) => wa_mesh_core::MeshPolicy::from_policy_text(&text)
            .map_err(|error| format!("roster_unsigned:policy_unreadable {} ({})", policy_path.display(), error.0))?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Err(format!("roster_unsigned:no policy.json pins a fleet key ({})", policy_path.display()))
        }
        Err(error) => return Err(format!("roster_unsigned:policy_unreadable {} ({})", policy_path.display(), error.kind())),
    };
    if !policy.has_pinned_key() {
        return Err(format!("roster_unsigned:roster_key_missing ({} pins no mesh.roster_key)", policy_path.display()));
    }
    let roster_path = env_path(MESH_ROSTER_ENV)
        .or_else(|| policy.roster_path(&config))
        .unwrap_or_else(|| config.join("mesh-roster.json"));
    let text = match std::fs::read_to_string(&roster_path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Err(format!("roster_unsigned:no signed mesh roster installed ({})", roster_path.display()))
        }
        Err(error) => return Err(format!("roster_unsigned:roster_unreadable {} ({})", roster_path.display(), error.kind())),
    };
    let named = |error: wa_mesh_core::roster::RosterError| {
        if error.0.starts_with("roster_") { error.0 } else { format!("roster_unverified:{}", error.0) }
    };
    let roster = wa_mesh_core::Roster::parse(&text).map_err(named)?;
    roster.verify(&RingVerify, &policy.roster_key.trim().to_ascii_lowercase(), now_s).map_err(named)?;
    Ok(roster)
}

/// `master` (or the legacy `admin`) is a master; anything else - including a missing role - is a guest:
/// a privilege is never the default.
fn normalize_role(role: Option<&str>) -> &'static str {
    match role {
        Some("master") | Some("admin") => "master",
        _ => "guest",
    }
}

impl Roster {
    pub fn read() -> Result<Self, String> {
        let bin = std::env::var(NODES_BIN_ENV)
            .ok()
            .filter(|value| !value.trim().is_empty())
            .unwrap_or_else(|| "wa".to_string());
        let mut command = Command::new(&bin);
        command.args(["nodes", "--json"]);
        let (code, stdout) = run_bounded(&mut command, Duration::from_secs(45))
            .map_err(|error| format!("roster_unavailable:{error}"))?;
        if code != Some(0) {
            return Err(format!("roster_unavailable:exit_{}", code.map(|c| c.to_string()).unwrap_or_else(|| "signal".into())));
        }
        Self::parse(&stdout)
    }

    /// The roster a secret may move by: the rendezvous' answer cross-checked against, and replaced by,
    /// the signed mesh roster ([`read_signed_roster`], [`Roster::overlay_signed`]).
    pub fn read_signed() -> Result<Self, String> {
        let now_s = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_secs())
            .unwrap_or(0);
        let signed = read_signed_roster(now_s)?;
        Self::read()?.overlay_signed(&signed, now_s)
    }

    /// Roles and keys from the signed roster (a master is a live node at level <= [`MASTER_MAX_LEVEL`]),
    /// with every place the rendezvous says otherwise recorded in [`Roster::conflicts`]. This node itself
    /// must be in the signed roster with the role the rendezvous gives it, or nothing is answered.
    pub fn overlay_signed(&self, signed: &wa_mesh_core::Roster, now_s: u64) -> Result<Self, String> {
        // name -> (role, key, revoked); a name the signed roster lists twice names nobody.
        let mut view: BTreeMap<String, Option<(&'static str, String, bool)>> = BTreeMap::new();
        for node in &signed.nodes {
            let role = if node.level <= MASTER_MAX_LEVEL { "master" } else { "guest" };
            let entry = Some((role, node.public_key.to_ascii_lowercase(), node.is_revoked(now_s)));
            view.entry(node.name.clone()).and_modify(|seen| *seen = None).or_insert(entry);
        }
        let mut out = Roster { local_name: self.local_name.clone(), signed: true, ..Roster::default() };
        let local = &self.local_name;
        match view.get(local) {
            None => return Err(format!("roster_disagrees:{local} not_in_signed_roster (this node)")),
            Some(None) => return Err(format!("roster_disagrees:{local} duplicate_name_in_signed_roster (this node)")),
            Some(Some((_, _, true))) => return Err(format!("roster_disagrees:{local} revoked_in_signed_roster (this node)")),
            Some(Some((role, key, false))) => {
                if *role != self.local_role {
                    return Err(format!("roster_disagrees:{local} role (rendezvous {}, signed roster {role})", self.local_role));
                }
                out.local_role = role.to_string();
                out.roles.insert(local.clone(), role.to_string());
                out.keys.insert(local.clone(), key.clone());
            }
        }
        for (name, rendezvous_role) in &self.roles {
            if name == local {
                continue;
            }
            let conflict = match view.get(name) {
                None => Some("not_in_signed_roster".to_string()),
                Some(None) => Some("duplicate_name_in_signed_roster".to_string()),
                Some(Some((_, _, true))) => Some("revoked_in_signed_roster".to_string()),
                Some(Some((role, key, false))) => {
                    out.roles.insert(name.clone(), role.to_string());
                    out.keys.insert(name.clone(), key.clone());
                    match self.keys.get(name) {
                        Some(claimed) if claimed != key => {
                            Some(format!("key (rendezvous {}.., signed roster {}..)", prefix(claimed), prefix(key)))
                        }
                        _ if rendezvous_role != role => Some(format!("role (rendezvous {rendezvous_role}, signed roster {role})")),
                        _ => None,
                    }
                }
            };
            if let Some(conflict) = conflict {
                out.roles.entry(name.clone()).or_insert_with(|| rendezvous_role.clone());
                out.conflicts.insert(name.clone(), conflict);
            }
        }
        // A node the signed roster names and the rendezvous does not list is still known by its signature.
        for (name, entry) in &view {
            if let (false, Some((role, key, false))) = (out.roles.contains_key(name), entry) {
                out.roles.insert(name.clone(), role.to_string());
                out.keys.insert(name.clone(), key.clone());
            }
        }
        Ok(out)
    }

    pub fn parse(text: &str) -> Result<Self, String> {
        let document: serde_json::Value = serde_json::from_str(text.trim())
            .or_else(|_| {
                let line = text.lines().rev().find(|line| line.trim_start().starts_with('{')).unwrap_or("");
                serde_json::from_str(line)
            })
            .map_err(|_| "roster_unreadable".to_string())?;
        let nodes = document["nodes"].as_array().ok_or_else(|| "roster_unreadable".to_string())?;
        let mut roster = Roster::default();
        for node in nodes {
            let Some(name) = node["name"].as_str().filter(|name| !name.is_empty()) else { continue };
            let role = normalize_role(node["role"].as_str());
            if node["local_node"].as_bool() == Some(true) {
                roster.local_name = name.to_string();
                roster.local_role = role.to_string();
            }
            roster.roles.insert(name.to_string(), role.to_string());
            if let Some(key) = node["public_key"].as_str().filter(|key| !key.is_empty()) {
                roster.keys.insert(name.to_string(), key.to_ascii_lowercase());
            }
        }
        if roster.local_name.is_empty() {
            return Err("roster_unreadable:no_local_node".to_string());
        }
        Ok(roster)
    }

    pub fn role(&self, name: &str) -> Option<&str> {
        self.roles.get(name).map(String::as_str)
    }

    pub fn key(&self, name: &str) -> Option<&str> {
        self.keys.get(name).map(String::as_str)
    }

    pub fn is_master(&self) -> bool {
        self.local_role == "master"
    }

    /// Why the signed roster and the rendezvous disagree about `name`, if they do.
    pub fn conflict(&self, name: &str) -> Option<&str> {
        self.conflicts.get(name).map(String::as_str)
    }
}

fn prefix(key: &str) -> &str {
    key.get(..16).unwrap_or(key)
}

/// Run a command with a deadline; stdout is collected, stderr dropped, stdin closed.
pub fn run_bounded(command: &mut Command, deadline: Duration) -> Result<(Option<i32>, String), String> {
    let mut child = command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|error| format!("spawn:{}", error.kind()))?;
    let mut stdout = child.stdout.take().expect("stdout piped");
    let reader = std::thread::spawn(move || {
        let mut text = String::new();
        let _ = stdout.read_to_string(&mut text);
        text
    });
    let started = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let text = reader.join().unwrap_or_default();
                return Ok((status.code(), text));
            }
            Ok(None) if started.elapsed() < deadline => std::thread::sleep(Duration::from_millis(25)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("timeout".to_string());
            }
            Err(error) => return Err(format!("wait:{}", error.kind())),
        }
    }
}

/// A 0700 directory under the temp dir, removed on drop. It only ever holds public halves, a known_hosts
/// line, an agent socket, ssh's debug log - and, for the length of one ssh-keygen call, a fresh private
/// key that is shredded before the directory is left.
pub struct PrivateDir(PathBuf);

impl PrivateDir {
    pub fn new(tag: &str) -> Result<Self, String> {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0);
        let path = std::env::temp_dir().join(format!("wa-{tag}-{}-{nanos}", std::process::id()));
        let mut builder = std::fs::DirBuilder::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            builder.mode(0o700);
        }
        builder.create(&path).map_err(|error| format!("private_dir:{}", error.kind()))?;
        Ok(PrivateDir(path))
    }

    pub fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for PrivateDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

pub fn ssh_supports_pq_keys() -> bool {
    Command::new("ssh")
        .args(["-Q", "key"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .map(|output| String::from_utf8_lossy(&output.stdout).lines().any(|line| line.trim() == PQ_KEY))
        .unwrap_or(false)
}

pub fn fingerprint_of(path: &Path) -> String {
    Command::new("ssh-keygen")
        .arg("-lf")
        .arg(path)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()
        .and_then(|output| String::from_utf8_lossy(&output.stdout).split_whitespace().nth(1).map(str::to_string))
        .unwrap_or_default()
}

/// Make one keypair in `dir`, read the private half into zeroizing memory, shred the file.
fn keygen(dir: &Path, key_type: &str, comment: &str) -> Result<(Zeroizing<String>, PublicKey), String> {
    let file = dir.join(key_type);
    let algorithm = if key_type == PQ_KEY { PQ_KEY } else { "ed25519" };
    let status = Command::new("ssh-keygen")
        .args(["-q", "-t", algorithm, "-N", "", "-C", comment, "-f"])
        .arg(&file)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map_err(|error| format!("ssh_keygen_unavailable:{}", error.kind()))?;
    if !status.success() {
        let _ = std::fs::remove_file(&file);
        return Err(format!("ssh_keygen_failed:{key_type}"));
    }
    let private = Zeroizing::new(std::fs::read_to_string(&file).map_err(|_| "ssh_keygen_output_unreadable".to_string())?);
    crate::cli::shred(&file)?;
    let public_path = file.with_extension("pub");
    let line = std::fs::read_to_string(&public_path).map_err(|_| "ssh_keygen_output_unreadable".to_string())?;
    let fingerprint = fingerprint_of(&public_path);
    let _ = std::fs::remove_file(&public_path);
    Ok((private, PublicKey { key_type: key_type.to_string(), fingerprint, line: line.trim().to_string() }))
}

/// What a probe of the target saw before any authentication.
#[derive(Clone, Debug, Default)]
pub struct Probe {
    pub kex: String,
    pub host_key: String,
    pub host_key_fingerprint: String,
    pub sig_algs: String,
}

pub fn is_pq_kex(kex: &str) -> bool {
    PQ_KEX.contains(&kex)
}

pub fn known_hosts_name(host: &str, port: u16) -> String {
    if port == 22 {
        host.to_string()
    } else {
        format!("[{host}]:{port}")
    }
}

/// Connect without any identity (every auth method off), offering PQ then classical KEX, and read from
/// ssh's own debug log which KEX was negotiated, the host key (accept-new into a scratch file), and the
/// signature algorithms the server announces. `None` = unreachable.
pub fn probe(host: &str, user: &str, port: u16, dir: &Path) -> Option<Probe> {
    let known_hosts = dir.join("probe_known_hosts");
    let log = dir.join("probe.log");
    let kex = format!("{},{CLASSICAL_KEX}", PQ_KEX.join(","));
    let mut command = Command::new("ssh");
    command
        .env_clear()
        .env("PATH", std::env::var("PATH").unwrap_or_default())
        .args(["-F", "/dev/null", "-v", "-E"])
        .arg(&log)
        .args(["-p", &port.to_string()])
        .args(["-o", "BatchMode=yes", "-o", "ConnectTimeout=8"])
        .args(["-o", &format!("KexAlgorithms={kex}")])
        .args(["-o", &format!("UserKnownHostsFile={}", known_hosts.display())])
        .args(["-o", "GlobalKnownHostsFile=/dev/null", "-o", "StrictHostKeyChecking=accept-new"])
        .args(["-o", "PubkeyAuthentication=no", "-o", "PasswordAuthentication=no"])
        .args(["-o", "KbdInteractiveAuthentication=no", "-o", "GSSAPIAuthentication=no"])
        .args(["-o", "HostbasedAuthentication=no", "-o", "IdentityAgent=none", "-o", "IdentitiesOnly=yes"])
        .arg(format!("{user}@{host}"))
        .arg("true");
    let _ = run_bounded(&mut command, Duration::from_secs(20));
    let text = std::fs::read_to_string(&log).unwrap_or_default();
    let negotiated = log_value(&text, "kex: algorithm: ");
    if negotiated.is_empty() || negotiated == "(no match)" {
        return None;
    }
    let sig_algs = text
        .lines()
        .find_map(|line| line.split_once("server-sig-algs=<").map(|(_, rest)| rest.trim_end_matches('>').to_string()))
        .unwrap_or_default();
    let (host_key, host_key_fingerprint) = read_pin(&known_hosts);
    Some(Probe { kex: negotiated, host_key, host_key_fingerprint, sig_algs })
}

/// The first `<type> <base64>` of a known_hosts file, and its fingerprint.
pub fn read_pin(known_hosts: &Path) -> (String, String) {
    let text = std::fs::read_to_string(known_hosts).unwrap_or_default();
    let Some(line) = text.lines().find(|line| !line.trim().is_empty()) else { return (String::new(), String::new()) };
    let fields: Vec<&str> = line.split_whitespace().collect();
    if fields.len() < 3 {
        return (String::new(), String::new());
    }
    (format!("{} {}", fields[1], fields[2]), fingerprint_of(known_hosts))
}

pub fn log_value(text: &str, marker: &str) -> String {
    text.lines()
        .find_map(|line| line.split_once(marker).map(|(_, rest)| rest.trim().to_string()))
        .unwrap_or_default()
}

pub struct EnrollRequest {
    pub node: String,
    pub host: String,
    pub user: String,
    pub port: u16,
    pub allow_classical_kex: bool,
}

/// `wa vault fleet enroll`. Returns the lines to print: names, fingerprints, public lines - never a value.
pub fn enroll(vault: &mut Vault, roster: &Roster, request: &EnrollRequest, actor: &Actor, now: i64) -> Result<Vec<String>, String> {
    valid_node(&request.node)?;
    valid_endpoint(&request.host, &request.user)?;
    let mut registry = load(vault)?;
    // Masters hold the collective fleet entries; a guest holds only what a grant names.
    let scope = if roster.is_master() {
        "fleet".to_string()
    } else if registry.granted(&roster.local_name, &request.node) {
        format!("grant:{}", roster.local_name)
    } else {
        return Err(format!("guest_not_vault_member:{}", roster.local_name));
    };
    let role = roster.role(&request.node).ok_or_else(|| format!("node_unknown:{}", request.node))?.to_string();
    let name = entry_name(&request.node);
    if registry.nodes.contains_key(&request.node) || vault.get_meta(&name).is_some() {
        return Err(format!("fleet_entry_exists:{} (wa vault fleet remove {} first)", request.node, request.node));
    }
    let dir = PrivateDir::new("fleet-enroll")?;
    let mut lines = Vec::new();
    // Probe first: a target that would be refused is refused before a key exists.
    let probe = probe(&request.host, &request.user, request.port, dir.path());
    if let Some(seen) = &probe {
        if !is_pq_kex(&seen.kex) && !request.allow_classical_kex {
            return Err(format!(
                "kex_not_post_quantum:{} negotiated {} (re-run with --allow-classical-kex to record the exception)",
                request.node, seen.kex
            ));
        }
    }
    let pq_local = ssh_supports_pq_keys();
    let comment = if scope == "fleet" {
        format!("{MARK} {} by:{}", request.node, roster.local_name)
    } else {
        format!("{MARK} {} {scope}", request.node)
    };
    let mut bundle: BTreeMap<String, String> = BTreeMap::new();
    let mut keys = Vec::new();
    let mut types = Vec::new();
    if pq_local {
        types.push(PQ_KEY);
    }
    types.push(CLASSICAL_KEY);
    for key_type in types {
        let (private, public) = keygen(dir.path(), key_type, &comment)?;
        bundle.insert(key_type.to_string(), private.to_string());
        keys.push(public);
    }
    let value = Zeroizing::new(serde_json::to_vec(&bundle).map_err(|_| "fleet_bundle_encode".to_string())?);
    for (_, private) in bundle.iter_mut() {
        zeroize::Zeroize::zeroize(private);
    }
    let auth = match (&probe, pq_local) {
        (_, false) => AUTH_CLASSICAL_LOCAL.to_string(),
        (None, true) => AUTH_UNPROBED.to_string(),
        (Some(seen), true) if seen.sig_algs.split(',').any(|alg| alg.trim() == PQ_KEY) => AUTH_PQ.to_string(),
        (Some(_), true) => AUTH_CLASSICAL_TARGET.to_string(),
    };
    vault.set(&name, Kind::Secret, &value, actor)?;
    let record = Record {
        role,
        host: request.host.clone(),
        user: request.user.clone(),
        port: request.port,
        allow_classical_kex: request.allow_classical_kex,
        keys,
        auth,
        host_key: probe.as_ref().map(|seen| seen.host_key.clone()).unwrap_or_default(),
        host_key_fingerprint: probe.as_ref().map(|seen| seen.host_key_fingerprint.clone()).unwrap_or_default(),
        probe: match &probe {
            Some(seen) => format!("kex {} at {now}", seen.kex),
            None => format!("unreachable at {now}"),
        },
        enrolled_at: now,
        enrolled_by: roster.local_name.clone(),
        held_by: vec![roster.local_name.clone()],
        scope: scope.clone(),
        ..Record::default()
    };
    registry.nodes.insert(request.node.clone(), record.clone());
    save(vault, &registry, actor)?;
    vault.note("fleet-enroll", actor, &name, 0, &scope)?;
    lines.push(format!("enrolled {name} ({scope}) for {} [{}]", request.node, record.role));
    lines.extend(describe(&request.node, &record));
    if let Some(seen) = &probe {
        if !is_pq_kex(&seen.kex) {
            lines.push(format!("WARNING: {} negotiates classical kex {} - recorded exception --allow-classical-kex", request.node, seen.kex));
        }
    }
    lines.push(format!("authorized_keys for {}@{} (public; append to ~{}/.ssh/authorized_keys on {}):", request.user, request.host, request.user, request.node));
    for key in &record.keys {
        lines.push(key.line.clone());
    }
    Ok(lines)
}

/// The non-secret description of a record, as `list` and `enroll` print it.
pub fn describe(node: &str, record: &Record) -> Vec<String> {
    let kex = if record.allow_classical_kex { "post-quantum preferred, classical allowed (recorded)" } else { "post-quantum only" };
    let mut lines = vec![format!(
        "{node}\trole {}\t{}@{}:{}\tkex {kex}\tauth {}",
        record.role, record.user, record.host, record.port, record.auth
    )];
    for key in &record.keys {
        lines.push(format!("  key {} {}", key.key_type, key.fingerprint));
    }
    if record.host_key.is_empty() {
        lines.push("  host_key unpinned (pinned at first wa ssh)".to_string());
    } else {
        let key_type = record.host_key.split_whitespace().next().unwrap_or("?");
        lines.push(format!("  host_key {key_type} {}", record.host_key_fingerprint));
    }
    let origin = if record.synced_from.is_empty() {
        "enrolled here".to_string()
    } else {
        format!("synced from {} at {}", record.synced_from, record.synced_at)
    };
    lines.push(format!(
        "  enrolled_at {} by {} ({})\theld_by {} ({origin})",
        record.enrolled_at,
        record.enrolled_by,
        record.scope,
        record.held_by.join(",")
    ));
    lines
}

pub fn list(vault: &mut Vault) -> Result<Vec<String>, String> {
    let registry = load(vault)?;
    let mut lines = Vec::new();
    if registry.nodes.is_empty() {
        lines.push("fleet: no entries".to_string());
    }
    for (node, record) in &registry.nodes {
        lines.extend(describe(node, record));
    }
    for grant in &registry.grants {
        lines.push(format!("grant {} -> {}\tgranted_at {} by {}", grant.guest, grant.target, grant.granted_at, grant.granted_by));
    }
    Ok(lines)
}

/// `grant <guest> <target>`: recorded, named, revocable. On a master it is the operator's decision in the
/// collective registry; on a guest it may only name the guest itself (that is where `wa ssh` reads it).
pub fn grant(vault: &mut Vault, roster: &Roster, guest: &str, target: &str, actor: &Actor, now: i64) -> Result<String, String> {
    valid_node(guest)?;
    valid_node(target)?;
    match roster.role(guest) {
        Some("guest") => {}
        Some(_) => return Err(format!("grant_not_a_guest:{guest} (a master reaches every node already)")),
        None => return Err(format!("node_unknown:{guest}")),
    }
    if roster.role(target).is_none() {
        return Err(format!("node_unknown:{target}"));
    }
    if guest == target {
        return Err("grant_self_target".to_string());
    }
    if !roster.is_master() && roster.local_name != guest {
        return Err(format!("guest_not_vault_member:{}", roster.local_name));
    }
    let mut registry = load(vault)?;
    if registry.granted(guest, target) {
        return Ok(format!("grant {guest} -> {target}: already recorded"));
    }
    registry.grants.push(Grant { guest: guest.into(), target: target.into(), granted_at: now, granted_by: actor.id() });
    save(vault, &registry, actor)?;
    vault.note("fleet-grant", actor, &format!("{guest}>{target}"), 0, "ok")?;
    Ok(format!("grant {guest} -> {target}: recorded"))
}

/// `revoke <guest> <target>`: the grant goes, and on the guest itself the granted entry goes with it.
pub fn revoke(vault: &mut Vault, roster: &Roster, guest: &str, target: &str, actor: &Actor) -> Result<Vec<String>, String> {
    valid_node(guest)?;
    valid_node(target)?;
    let mut registry = load(vault)?;
    let before = registry.grants.len();
    registry.grants.retain(|grant| !(grant.guest == guest && grant.target == target));
    if registry.grants.len() == before {
        return Err(format!("grant_unknown:{guest}>{target}"));
    }
    let mut lines = vec![format!("grant {guest} -> {target}: revoked")];
    let scope = format!("grant:{guest}");
    if registry.nodes.get(target).is_some_and(|record| record.scope == scope) {
        registry.nodes.remove(target);
        if vault.get_meta(&entry_name(target)).is_some() {
            vault.delete(&entry_name(target), actor)?;
        }
        lines.push(format!("{}: deleted; remove the line '{MARK} {target} {scope}' from {target}'s authorized_keys", entry_name(target)));
    }
    let _ = roster;
    save(vault, &registry, actor)?;
    vault.note("fleet-revoke", actor, &format!("{guest}>{target}"), 0, "ok")?;
    Ok(lines)
}

/// `remove <node>`: the entry and its record (to re-enroll or retire a node).
pub fn remove(vault: &mut Vault, node: &str, actor: &Actor) -> Result<String, String> {
    valid_node(node)?;
    let mut registry = load(vault)?;
    let had_record = registry.nodes.remove(node).is_some();
    let name = entry_name(node);
    let had_entry = vault.get_meta(&name).is_some();
    if !had_record && !had_entry {
        return Err(format!("fleet_entry_missing:{node}"));
    }
    if had_entry {
        vault.delete(&name, actor)?;
    }
    save(vault, &registry, actor)?;
    Ok(format!("{name}: removed; remove the '{MARK} {node}' line(s) from {node}'s authorized_keys"))
}

/// `authorize --line '<public line>' [--file <authorized_keys>]`: append a marked public line once. Run
/// on the target. Anything that is not one marked public key line is refused (a private key never fits).
pub fn authorize(line: &str, file: &Path) -> Result<String, String> {
    let line = line.trim();
    let fields: Vec<&str> = line.split_whitespace().collect();
    if line.contains('\n') || line.contains("PRIVATE KEY") || fields.len() < 4 || fields[2] != MARK {
        return Err(format!("authorize_line_invalid: expected '<type> <base64> {MARK} <node> ...'"));
    }
    if fields[0] != PQ_KEY && fields[0] != CLASSICAL_KEY {
        return Err(format!("authorize_key_type_invalid:{}", fields[0]));
    }
    let existing = std::fs::read_to_string(file).unwrap_or_default();
    if existing.lines().any(|current| current.split_whitespace().nth(1) == Some(fields[1])) {
        return Ok(format!("authorized_keys: already present ({})", file.display()));
    }
    if let Some(parent) = file.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    use std::io::Write;
    let mut handle = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(file)
        .map_err(|error| format!("authorized_keys_open:{}", error.kind()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = handle.set_permissions(std::fs::Permissions::from_mode(0o600));
    }
    let separator = if existing.is_empty() || existing.ends_with('\n') { "" } else { "\n" };
    writeln!(handle, "{separator}{line}").map_err(|error| format!("authorized_keys_write:{}", error.kind()))?;
    Ok(format!("authorized_keys: appended {} {} ({})", fields[0], fields[3], file.display()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ssh;

    #[test]
    fn the_roster_role_is_verified_master_or_else_guest() {
        let roster = Roster::parse(
            r#"{"nodes":[{"name":"avell","role":"master","local_node":true},{"name":"work","role":"admin"},
            {"name":"mail","role":"guest"},{"name":"odd"},{"name":"typo","role":"Master"}]}"#,
        )
        .expect("roster");
        assert_eq!((roster.local_name.as_str(), roster.local_role.as_str()), ("avell", "master"));
        assert_eq!(roster.role("work"), Some("master"));
        assert_eq!(roster.role("mail"), Some("guest"));
        // No role, or one that is not exactly master/admin, is never a privilege.
        assert_eq!(roster.role("odd"), Some("guest"));
        assert_eq!(roster.role("typo"), Some("guest"));
        assert!(Roster::parse(r#"{"nodes":[{"name":"x","role":"master"}]}"#).is_err(), "no local node");
        assert!(Roster::parse("not json").is_err());
    }

    /// A fleet-key-signed roster in the wa-mesh-core format: (name, level, ed25519 public hex).
    fn signed_roster(fleet_seed: [u8; 32], nodes: &[(&str, u8, String)]) -> (wa_mesh_core::Roster, String) {
        use ring::signature::KeyPair;
        struct Seed([u8; 32]);
        impl wa_mesh_core::roster::RosterSigner for Seed {
            fn public_key(&self) -> String {
                let pair = ring::signature::Ed25519KeyPair::from_seed_unchecked(&self.0).unwrap();
                crate::hex::encode(pair.public_key().as_ref())
            }
            fn sign_message(&mut self, message: &str) -> Result<String, String> {
                let pair = ring::signature::Ed25519KeyPair::from_seed_unchecked(&self.0).unwrap();
                Ok(crate::hex::encode(pair.sign(message.as_bytes()).as_ref()))
            }
        }
        let mut roster = wa_mesh_core::Roster {
            version: 1,
            fleet: "test".into(),
            issued_at: 1,
            expires_at: 0,
            nodes: nodes
                .iter()
                .map(|(name, level, key)| wa_mesh_core::RosterNode {
                    node_id: wa_mesh_core::crypto::derive_node_id(key).unwrap(),
                    public_key: key.clone(),
                    name: name.to_string(),
                    level: *level,
                    addresses: Vec::new(),
                    revoked_at: 0,
                })
                .collect(),
            revision: 0,
            prev_hash: String::new(),
            signature: String::new(),
        };
        let mut signer = Seed(fleet_seed);
        roster.sign_with(&mut signer).unwrap();
        (roster, wa_mesh_core::roster::RosterSigner::public_key(&signer))
    }

    fn public_of(seed: u8) -> String {
        use ring::signature::KeyPair;
        crate::hex::encode(ring::signature::Ed25519KeyPair::from_seed_unchecked(&[seed; 32]).unwrap().public_key().as_ref())
    }

    #[test]
    fn the_signed_roster_decides_roles_and_keys_and_a_disagreeing_rendezvous_is_named() {
        let (avell, openclaw, mallory, mail) = (public_of(1), public_of(2), public_of(3), public_of(4));
        let (signed, fleet_key) =
            signed_roster([9; 32], &[("avell", 0, avell.clone()), ("openclaw", 1, openclaw.clone()), ("mail", 2, mail.clone())]);
        assert!(signed.verify(&RingVerify, &fleet_key, 10).is_ok(), "the ring verifier accepts the fleet signature");
        let mut forged = signed.clone();
        forged.nodes[1].level = 0;
        assert!(forged.verify(&RingVerify, &fleet_key, 10).is_err(), "a changed level breaks the signature");

        let honest = Roster::parse(&format!(
            r#"{{"nodes":[{{"name":"avell","role":"master","local_node":true}},
            {{"name":"openclaw","role":"master","public_key":"{openclaw}"}},{{"name":"mail","role":"guest"}}]}}"#
        ))
        .unwrap();
        assert!(!honest.signed, "wa nodes --json alone is never the signed roster");
        let view = honest.overlay_signed(&signed, 10).expect("agreeing roster");
        assert!(view.signed && view.conflicts.is_empty());
        assert_eq!((view.role("openclaw"), view.key("openclaw")), (Some("master"), Some(openclaw.as_str())));
        assert_eq!(view.key("avell"), Some(avell.as_str()), "this node's own key is the signed one");
        assert_eq!(view.role("mail"), Some("guest"));

        // The rendezvous substitutes a key for a master: the conflict is named, the signed key is kept.
        let evil = Roster::parse(&format!(
            r#"{{"nodes":[{{"name":"avell","role":"master","local_node":true}},
            {{"name":"openclaw","role":"master","public_key":"{mallory}"}},{{"name":"mail","role":"master"}},
            {{"name":"ghost","role":"master","public_key":"{mallory}"}}]}}"#
        ))
        .unwrap();
        let view = evil.overlay_signed(&signed, 10).expect("overlay");
        assert!(view.conflict("openclaw").is_some_and(|why| why.starts_with("key")), "{:?}", view.conflicts);
        assert_eq!(view.key("openclaw"), Some(openclaw.as_str()));
        assert!(view.conflict("mail").is_some_and(|why| why.starts_with("role")), "a guest promoted by the rendezvous");
        assert_eq!(view.conflict("ghost"), Some("not_in_signed_roster"));

        // This node itself: absent from the signed roster, or a role the signed roster does not give it.
        let stranger = Roster::parse(r#"{"nodes":[{"name":"zed","role":"master","local_node":true}]}"#).unwrap();
        assert!(stranger.overlay_signed(&signed, 10).unwrap_err().starts_with("roster_disagrees:zed not_in_signed_roster"));
        let promoted = Roster::parse(r#"{"nodes":[{"name":"mail","role":"master","local_node":true}]}"#).unwrap();
        assert!(promoted.overlay_signed(&signed, 10).unwrap_err().starts_with("roster_disagrees:mail role"));
    }

    #[test]
    fn the_header_comes_from_sshs_own_debug_log() {
        let log = "debug1: kex: algorithm: mlkem768x25519-sha256\n\
            debug1: kex: host key algorithm: ssh-ed25519\n\
            debug1: Server accepts key: /tmp/wa-ssh-1-2/ssh-mldsa44-ed25519.pub MLDSA44-ED25519 SHA256:abc explicit\n\
            Authenticated to 127.0.0.1 ([127.0.0.1]:2222) using \"publickey\".\n";
        let seen = ssh::negotiated(log);
        assert_eq!(seen.kex, "mlkem768x25519-sha256");
        assert_eq!(seen.key_type, PQ_KEY);
        assert_eq!(seen.key_fingerprint, "SHA256:abc");
        assert!(seen.authenticated);
        assert!(is_pq_kex(&seen.kex) && !is_pq_kex("curve25519-sha256"));
    }

    #[test]
    fn failures_are_named() {
        let kex = "Unable to negotiate with 1.2.3.4 port 22: no matching key exchange method found. Their offer: curve25519-sha256";
        assert!(ssh::failure_reason("n", kex, Some(255)).starts_with("kex_not_post_quantum:n"));
        assert!(ssh::failure_reason("n", "Host key verification failed.", Some(255)).starts_with("host_key_mismatch:n"));
        assert!(ssh::failure_reason("n", "Permission denied (publickey).", Some(255)).starts_with("auth_refused:n"));
        assert!(ssh::failure_reason("n", "connect to host x port 22: Connection refused", Some(255)).starts_with("unreachable:n"));
    }

    #[test]
    fn the_kex_is_pinned_unless_the_exception_was_recorded() {
        assert_eq!(ssh::kex_list(false), PQ_KEX.join(","));
        assert!(ssh::kex_list(true).starts_with(&PQ_KEX.join(",")) && ssh::kex_list(true).contains("curve25519-sha256"));
        assert_eq!(ssh::offered_types(AUTH_PQ), vec![PQ_KEY]);
        assert_eq!(ssh::offered_types(AUTH_CLASSICAL_TARGET), vec![CLASSICAL_KEY]);
        assert_eq!(ssh::offered_types(AUTH_UNPROBED), vec![PQ_KEY, CLASSICAL_KEY]);
    }

    #[test]
    fn authorize_takes_one_marked_public_line_and_never_a_private_key() {
        let dir = PrivateDir::new("fleet-authorize-test").expect("dir");
        let file = dir.path().join("authorized_keys");
        assert!(authorize("-----BEGIN OPENSSH PRIVATE KEY----- b3Blbn wa-fleet-recovery x", &file).is_err());
        assert!(authorize("ssh-ed25519 AAAA some-other-comment x", &file).is_err());
        assert!(authorize("ssh-rsa AAAA wa-fleet-recovery x", &file).is_err());
        let line = "ssh-ed25519 AAAAC3Nza wa-fleet-recovery nextcloud by:avell";
        assert!(authorize(line, &file).expect("append").contains("appended"));
        assert!(authorize(line, &file).expect("again").contains("already present"));
        assert_eq!(std::fs::read_to_string(&file).unwrap().lines().count(), 1);
        assert!(valid_node("../x").is_err() && valid_node("nextcloud").is_ok());
        assert!(valid_endpoint("-oProxyCommand=x", "u").is_err() && valid_endpoint("10.0.0.2", "root").is_ok());
    }
}

