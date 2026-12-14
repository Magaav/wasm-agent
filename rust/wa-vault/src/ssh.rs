//! `wa ssh <node> [-- <cmd>]`: reach a node through its fleet entry, by reference.
//!
//! The private half never leaves this process except into `ssh-add`'s stdin, and `ssh-add` hands it to a
//! per-run `ssh-agent` whose socket lives in a 0700 scratch directory. ssh itself gets an environment
//! with nothing but `PATH` (and `TERM`/`LANG` for a terminal) plus `SSH_AUTH_SOCK`, `-F /dev/null` (no
//! user config), `IdentitiesOnly=yes` with the PUBLIC half as `IdentityFile`, the pinned known_hosts
//! line, and `KexAlgorithms` pinned to the post-quantum hybrids (classical appended only for an entry
//! enrolled with `--allow-classical-kex`). The agent is killed and the directory removed when the run
//! ends. The first line this prints (stderr) is the negotiated KEX and key type, read from ssh's own
//! debug log.
use std::collections::BTreeMap;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use zeroize::Zeroize;

use crate::fleet::{self, PrivateDir, AUTH_PQ, CLASSICAL_KEX, CLASSICAL_KEY, PQ_KEX, PQ_KEY};
use crate::{Actor, Vault};

fn path_env() -> String {
    std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".to_string())
}

/// A per-run ssh-agent, killed on drop.
struct Agent {
    child: Child,
    socket: PathBuf,
}

impl Agent {
    fn start(dir: &Path) -> Result<Self, String> {
        let socket = dir.join("agent.sock");
        let child = Command::new("ssh-agent")
            .env_clear()
            .env("PATH", path_env())
            .args(["-D", "-a"])
            .arg(&socket)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| format!("ssh_agent_unavailable:{}", error.kind()))?;
        let agent = Agent { child, socket };
        let started = Instant::now();
        while !agent.socket.exists() {
            if started.elapsed() > Duration::from_secs(5) {
                return Err("ssh_agent_no_socket".to_string());
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        Ok(agent)
    }

    fn add(&self, private: &str) -> Result<(), String> {
        let mut child = Command::new("ssh-add")
            .env_clear()
            .env("PATH", path_env())
            .env("SSH_AUTH_SOCK", &self.socket)
            .args(["-q", "-"])
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| format!("ssh_add_unavailable:{}", error.kind()))?;
        if let Some(mut stdin) = child.stdin.take() {
            stdin.write_all(private.as_bytes()).map_err(|_| "ssh_add_write".to_string())?;
        }
        let status = child.wait().map_err(|_| "ssh_add_wait".to_string())?;
        if !status.success() {
            return Err("ssh_agent_add_failed".to_string());
        }
        Ok(())
    }
}

impl Drop for Agent {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// Which keys to offer, in order, for a record's recorded auth.
pub fn offered_types(auth: &str) -> Vec<&'static str> {
    if auth == AUTH_PQ {
        vec![PQ_KEY]
    } else if auth.starts_with("classical") {
        vec![CLASSICAL_KEY]
    } else {
        vec![PQ_KEY, CLASSICAL_KEY]
    }
}

pub fn kex_list(allow_classical: bool) -> String {
    let pq = PQ_KEX.join(",");
    if allow_classical {
        format!("{pq},{CLASSICAL_KEX}")
    } else {
        pq
    }
}

/// What ssh's own debug log says was negotiated.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Negotiated {
    pub kex: String,
    pub host_key_alg: String,
    pub key_type: String,
    pub key_fingerprint: String,
    pub authenticated: bool,
}

pub fn negotiated(log: &str) -> Negotiated {
    let mut seen = Negotiated {
        kex: fleet::log_value(log, "kex: algorithm: "),
        host_key_alg: fleet::log_value(log, "kex: host key algorithm: "),
        authenticated: log.lines().any(|line| line.contains("Authenticated to ")),
        ..Negotiated::default()
    };
    if let Some(rest) = log.lines().find_map(|line| line.split_once("Server accepts key: ").map(|(_, rest)| rest.to_string())) {
        let fields: Vec<&str> = rest.split_whitespace().collect();
        if let Some(path) = fields.first() {
            let stem = Path::new(path).file_stem().and_then(|stem| stem.to_str()).unwrap_or("");
            seen.key_type = stem.to_string();
        }
        seen.key_fingerprint = fields.iter().find(|field| field.starts_with("SHA256:")).map(|f| f.to_string()).unwrap_or_default();
    }
    seen
}

/// The named refusal for a run that did not authenticate.
pub fn failure_reason(node: &str, log: &str, code: Option<i32>) -> String {
    if log.contains("no matching key exchange method") {
        let offer = log
            .lines()
            .find_map(|line| line.split_once("Their offer: ").map(|(_, rest)| rest.trim().to_string()))
            .unwrap_or_default();
        return format!("kex_not_post_quantum:{node} (server offers: {offer})");
    }
    if log.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") || log.contains("Host key verification failed") {
        return format!("host_key_mismatch:{node} (pinned host key differs; never auto-trusted)");
    }
    if log.contains("Permission denied") {
        return format!("auth_refused:{node} (is the {} line installed in its authorized_keys?)", fleet::MARK);
    }
    for marker in ["Connection refused", "timed out", "No route to host", "Could not resolve", "Network is unreachable"] {
        if log.contains(marker) {
            return format!("unreachable:{node} ({marker})");
        }
    }
    format!("ssh_failed:{node} (exit {})", code.map(|c| c.to_string()).unwrap_or_else(|| "signal".into()))
}

/// Run ssh to `node`. `Ok(code)` is ssh's own exit code after an authenticated session; every refusal
/// before or during the handshake is `Err(<reason word>:...)`.
pub fn connect(vault: &mut Vault, node: &str, command: &[String], actor: &Actor) -> Result<i32, String> {
    fleet::valid_node(node)?;
    let mut registry = fleet::load(vault)?;
    let record = registry
        .nodes
        .get(node)
        .cloned()
        .ok_or_else(|| format!("fleet_entry_missing:{node} (wa vault fleet enroll {node} --host <h> --user <u>)"))?;
    if record.host.trim().is_empty() || record.user.trim().is_empty() {
        return Err(format!("endpoint_unknown:{node}"));
    }
    let name = fleet::entry_name(node);
    if vault.get_meta(&name).is_none() {
        return Err(format!("fleet_entry_missing:{node}"));
    }
    let dir = PrivateDir::new("ssh")?;
    let agent = Agent::start(dir.path())?;
    let mut identity_files = Vec::new();
    {
        let value = vault.use_by_ref(&name, &Actor::Kernel)?;
        let mut bundle: BTreeMap<String, String> =
            serde_json::from_slice(&value).map_err(|_| "fleet_entry_unreadable".to_string())?;
        let mut result = Ok(());
        for key_type in offered_types(&record.auth) {
            let Some(private) = bundle.get(key_type) else { continue };
            let Some(public) = record.keys.iter().find(|key| key.key_type == key_type) else { continue };
            if let Err(error) = agent.add(private) {
                result = Err(error);
                break;
            }
            let path = dir.path().join(format!("{key_type}.pub"));
            if let Err(error) = std::fs::write(&path, format!("{}\n", public.line)) {
                result = Err(format!("public_write:{}", error.kind()));
                break;
            }
            identity_files.push(path);
        }
        for (_, private) in bundle.iter_mut() {
            private.zeroize();
        }
        result?;
    }
    if identity_files.is_empty() {
        return Err(format!("fleet_entry_missing:{node} (no usable key for auth '{}')", record.auth));
    }
    let known_hosts = dir.path().join("known_hosts");
    let pinned = !record.host_key.trim().is_empty();
    if pinned {
        std::fs::write(&known_hosts, format!("{} {}\n", fleet::known_hosts_name(&record.host, record.port), record.host_key))
            .map_err(|error| format!("known_hosts_write:{}", error.kind()))?;
    }
    let log = dir.path().join("ssh.log");
    let interactive = command.is_empty();
    let mut ssh = Command::new("ssh");
    ssh.env_clear().env("PATH", path_env()).env("SSH_AUTH_SOCK", &agent.socket);
    for passthrough in ["TERM", "LANG"] {
        if let Ok(value) = std::env::var(passthrough) {
            ssh.env(passthrough, value);
        }
    }
    ssh.args(["-F", "/dev/null", "-v", "-E"])
        .arg(&log)
        .args(["-p", &record.port.to_string()])
        .args(["-o", &format!("KexAlgorithms={}", kex_list(record.allow_classical_kex))])
        .args(["-o", &format!("UserKnownHostsFile={}", known_hosts.display())])
        .args(["-o", "GlobalKnownHostsFile=/dev/null"])
        .args(["-o", if pinned { "StrictHostKeyChecking=yes" } else { "StrictHostKeyChecking=accept-new" }])
        .args(["-o", "IdentitiesOnly=yes", "-o", "PasswordAuthentication=no", "-o", "KbdInteractiveAuthentication=no"])
        .args(["-o", "ConnectTimeout=15"]);
    for path in &identity_files {
        ssh.args(["-o", &format!("IdentityFile={}", path.display())]);
    }
    if !interactive {
        ssh.args(["-o", "BatchMode=yes"]);
    }
    ssh.arg(format!("{}@{}", record.user, record.host));
    if !interactive {
        ssh.arg("--").args(command);
    }
    ssh.stdin(Stdio::inherit());
    if interactive {
        ssh.stdout(Stdio::inherit()).stderr(Stdio::inherit());
    } else {
        ssh.stdout(Stdio::piped()).stderr(Stdio::piped());
    }
    let mut child = ssh.spawn().map_err(|error| format!("ssh_unavailable:{}", error.kind()))?;
    // Remote output cannot precede authentication, and a piped child blocks on a full pipe harmlessly:
    // so the header is printed before a single remote byte is forwarded.
    let mut status = None;
    let mut header_done = false;
    loop {
        let text = std::fs::read_to_string(&log).unwrap_or_default();
        let seen = negotiated(&text);
        if seen.authenticated {
            print_header(node, &seen, pinned);
            header_done = true;
            break;
        }
        match child.try_wait() {
            Ok(Some(exit)) => {
                status = Some(exit);
                break;
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(15)),
            Err(_) => break,
        }
    }
    let pumps = if interactive {
        Vec::new()
    } else {
        let mut out = child.stdout.take().expect("piped");
        let mut err = child.stderr.take().expect("piped");
        vec![
            std::thread::spawn(move || {
                let _ = std::io::copy(&mut out, &mut std::io::stdout());
                let _ = std::io::stdout().flush();
            }),
            std::thread::spawn(move || {
                let _ = std::io::copy(&mut err, &mut std::io::stderr());
            }),
        ]
    };
    let status = match status {
        Some(status) => status,
        None => child.wait().map_err(|_| "ssh_wait".to_string())?,
    };
    for pump in pumps {
        let _ = pump.join();
    }
    drop(agent);
    let text = std::fs::read_to_string(&log).unwrap_or_default();
    let seen = negotiated(&text);
    if !seen.authenticated {
        return Err(failure_reason(node, &text, status.code()));
    }
    if !header_done {
        print_header(node, &seen, pinned);
    }
    if !pinned {
        let (host_key, fingerprint) = fleet::read_pin(&known_hosts);
        if !host_key.is_empty() {
            if let Some(entry) = registry.nodes.get_mut(node) {
                entry.host_key = host_key;
                entry.host_key_fingerprint = fingerprint.clone();
            }
            fleet::save(vault, &registry, actor)?;
            eprintln!("wa ssh: {node}: host key pinned at first use ({fingerprint})");
        }
    }
    Ok(status.code().unwrap_or(255))
}

fn print_header(node: &str, seen: &Negotiated, pinned: bool) {
    let class = if fleet::is_pq_kex(&seen.kex) { "post-quantum" } else { "CLASSICAL" };
    let key = if seen.key_type.is_empty() { "?".to_string() } else { seen.key_type.clone() };
    eprintln!(
        "wa ssh {node}: kex {} ({class}), key {key} {}, host key {} ({})",
        seen.kex,
        seen.key_fingerprint,
        seen.host_key_alg,
        if pinned { "pinned" } else { "first use" }
    );
    if !fleet::is_pq_kex(&seen.kex) {
        eprintln!("wa ssh: WARNING {node} kex {} is not post-quantum (exception recorded at enrollment: --allow-classical-kex)", seen.kex);
    }
}
