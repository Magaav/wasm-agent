//! `wa vault ...` — the operator's terminal.
//!
//! Two rules shape this file, and both are about the value never landing somewhere it can be read
//! later:
//!
//! 1. **A value is never an argument.** `set`, `rotate` and `sign` read their input from `--from <path>`
//!    or `--stdin`; there is no positional value form, because a shell history, a process listing and
//!    a terminal scrollback are all places a secret is copied to for free.
//! 2. **Only `reveal` prints a value.** Every other command prints names, versions, protection, paths
//!    and reason words. `wa vault sign` prints the *signature*; the seed stays in the vault.
//!
//! `--dir` (or `WASM_AGENT_VAULT_DIR`) is required. The command refuses to guess a vault directory, so
//! a test in a temp directory can never reach a node's real vault by being run in the wrong place.
//!
//! Wiring: `--route` free dispatch is `run(args)`; the node binary calls it from `main.rs` for
//! `wa vault`. Until that line lands (it is owned by the `wa-host` stream), `cargo run -p wa-vault
//! --bin wa-vault -- <args>` is the same code.
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use crate::fleet;
use crate::fleet_sync;
use crate::migrate;
use crate::policy::Policy;
use crate::store::FileStore;
use crate::{Actor, Kind, Vault, VaultOptions};

/// Where the vault directory comes from. An unset directory is a refusal, never a default.
pub const DIR_ENV: &str = "WASM_AGENT_VAULT_DIR";

pub fn run(args: &[String]) -> Option<i32> {
    let mut rest = args;
    if rest.first().map(String::as_str) == Some("vault") {
        rest = &rest[1..];
    }
    match dispatch(rest) {
        Ok(()) => Some(0),
        Err(error) => {
            eprintln!("vault: {error}");
            Some(1)
        }
    }
}

fn dispatch(args: &[String]) -> Result<(), String> {
    let options = Flags::parse(args)?;
    let command = options.command.as_str();
    match command {
        "" | "help" | "--help" | "-h" => {
            println!("{USAGE}");
            Ok(())
        }
        "status" => status_command(&options),
        #[cfg(feature = "go-chat")]
        "go-chat" => crate::broker::go_chat(|| open_vault(&options), &operator_actor()),
        #[cfg(feature = "go-chat")]
        "go-forward" => crate::broker::forward(open_vault(&options)?, &operator_actor()),
        "broker" => {
            if !options.has("--stdio") || !options.positional.is_empty() {
                return Err("broker_stdio_required".into());
            }
            use std::io::{BufRead, Write};
            let stdin = std::io::stdin();
            let mut out = std::io::stdout().lock();
            for line in stdin.lock().lines() {
                let line = line.map_err(|_| "broker_read".to_string())?;
                if line.trim().is_empty() {
                    continue;
                }
                let request: serde_json::Value = serde_json::from_str(&line).map_err(|_| "broker_request".to_string())?;
                let answer = match crate::broker::dispatch(request) {
                    Ok(value) => value,
                    Err(error) => serde_json::json!({"error": error}),
                };
                writeln!(out, "{answer}").map_err(|_| "broker_write".to_string())?;
                out.flush().map_err(|_| "broker_write".to_string())?;
            }
            Ok(())
        }
        "provider" => provider_command(&options),
        "ensure" => {
            // A misspelled --check or a dangling --dir must never provision
            // the default vault. Do not echo arbitrary arguments on refusal.
            let mut seen = std::collections::HashSet::new();
            if !options.positional.is_empty() || options.flags.iter().any(|(flag, value)| {
                !seen.insert(flag) || match flag.as_str() {
                    "--check" | "--json" => value.is_some(),
                    "--dir" => value.as_ref().is_none_or(|v| v.trim().is_empty()),
                    _ => true,
                }
            }) {
                return Err("vault_ensure_arguments_invalid".into());
            }
            let dir = vault_dir(&options)?;
            let report = crate::ensure::ensure(&wa_keystore::Options::from_env(dir), !options.has("--check"));
            if options.has("--json") {
                println!("{}", serde_json::json!(report));
            } else {
                println!("vault_ensure: {} action={} protection={} verified={} automatic={} next={}",
                    report.state, report.action, report.protection.unwrap_or("none"), report.verified, report.automatic, report.next);
            }
            if report.provisioned { Ok(()) } else { Err(format!("{}: {}", report.state, report.next)) }
        }
        "init" => init_command(&options),
        "unlock" => unlock_command(&options, options.has("--recovery-code")),
        "recover" => {
            if !options.has("--recovery-code") {
                return Err("flag_required:--recovery-code".to_string());
            }
            unlock_command(&options, true)
        }
        #[cfg(all(target_os = "linux", any(target_arch = "x86_64", target_arch = "aarch64")))]
        "migrate-keyring" => {
            let base = wa_keystore::Options::new(vault_dir(&options)?);
            let proof = if options.has("--recovery-code") {
                base.with_recovery_code(read_secret(&options, "recovery code", false)?.as_str())
            } else {
                base.with_passphrase(read_secret(&options, "passphrase", false)?.as_str())
            };
            wa_keystore::Keystore::migrate_keyring(&proof).map_err(keystore_error)?;
            println!("keyring v2 verified");
            Ok(())
        }
        "lock" => lock_command(&options),
        "slot" => slot_command(&options),
        "reinit" => reinit_command(&options),
        "list" => {
            let vault = open_vault(&options)?;
            let entries = vault.list();
            if entries.is_empty() {
                println!("vault: empty");
            }
            for (name, meta) in entries {
                println!(
                    "{name}\t{}\tversion {}\tcreated {}\trotated {}\towner {}",
                    meta.kind.as_str(),
                    meta.version,
                    meta.created,
                    meta.rotated_at,
                    meta.owner
                );
            }
            Ok(())
        }
        "show" => {
            let name = options.required(0)?;
            let vault = open_vault(&options)?;
            let meta = vault.get_meta(&name).ok_or_else(|| "vault_unknown_entry".to_string())?;
            println!("name: {name}");
            println!("kind: {}", meta.kind.as_str());
            println!("version: {}", meta.version);
            println!("created: {}", meta.created);
            println!("rotated_at: {}", meta.rotated_at);
            println!("owner: {}", meta.owner);
            println!("allowed: {}", meta.allowed.join(","));
            Ok(())
        }
        "set" => {
            let name = options.required(0)?;
            let kind = match options.flag("--kind").unwrap_or_else(|| "secret".to_string()).as_str() {
                "secret" => Kind::Secret,
                "ed25519" => Kind::Ed25519,
                other => return Err(format!("kind_unknown:{other}")),
            };
            let value = read_value(&options)?;
            let mut vault = open_vault(&options)?;
            let actor = operator_actor();
            let meta = vault.set(&name, kind, &value, &actor)?;
            println!("{name}: {} version {}", meta.kind.as_str(), meta.version);
            Ok(())
        }
        "rotate" => {
            let name = options.required(0)?;
            let replacement = read_value(&options).ok();
            let mut vault = open_vault(&options)?;
            let meta = vault.rotate(&name, &operator_actor(), replacement.as_deref())?;
            println!("{name}: version {} (previous kept for {}s)", meta.version, vault.rotation_window());
            Ok(())
        }
        "delete" => {
            let name = options.required(0)?;
            let mut vault = open_vault(&options)?;
            vault.delete(&name, &operator_actor())?;
            println!("{name}: deleted");
            Ok(())
        }
        "reveal" => {
            let name = options.required(0)?;
            let mut vault = open_vault(&options)?;
            let value = vault.reveal(&name, &operator_actor())?;
            // The one command that writes a value out, to the operator's own terminal.
            use std::io::Write;
            std::io::stdout()
                .write_all(&value)
                .map_err(|error| format!("stdout:{error}"))?;
            println!();
            Ok(())
        }
        "public-key" => {
            let name = options.required(0)?;
            let vault = open_vault(&options)?;
            println!("{}", crate::hex::encode(&vault.public_key(&name)?));
            Ok(())
        }
        "sign" => {
            let name = options.required(0)?;
            let message = read_value(&options)?;
            let mut vault = open_vault(&options)?;
            let signature = vault.sign(&name, &operator_actor(), &message)?;
            println!("{}", crate::hex::encode(&signature));
            Ok(())
        }
        "import-ed25519" => {
            let name = options.required(0)?;
            let path = options.flag("--from").ok_or_else(|| "flag_required:--from".to_string())?;
            let bytes = std::fs::read(&path).map_err(|error| format!("read_seed:{error}"))?;
            // The operator's own tooling decides the file format (`wa fleet keygen` writes pkcs8 hex,
            // `node.key` too, a hand-made key may be 32 raw bytes): `seed::read` accepts what an
            // operator actually has and names what it read.
            let (seed, format) = crate::seed::read(&bytes)?;
            let mut vault = open_vault(&options)?;
            let actor = operator_actor();
            let meta = vault.import_ed25519(&name, &seed, &actor)?;
            println!("{name}: ed25519 version {} (read as {})", meta.version, format.as_str());
            println!("public_key: {}", crate::hex::encode(&vault.public_key(&name)?));
            if options.has("--shred") {
                shred(Path::new(&path))?;
                // The chain is what an operator reads afterwards to see that the source file is gone
                // (`wa vault audit tail`); the line says which entry and which name, never a value.
                vault.note("shred-source", &actor, &name, meta.version, "ok")?;
                println!("source: shredded ({path})");
            } else {
                println!("source: kept ({path}); pass --shred to destroy it after verification");
            }
            Ok(())
        }
        "import-string" => {
            let id = options.required(0)?;
            let name = fleet_sync::string_entry_name(&id)?;
            if options.positional.len() != 1 || options.flags.iter().any(|(k,v)| {
                !matches!(k.as_str(), "--dir" | "--from") || v.is_none()
                    || options.flags.iter().filter(|(other,_)| other == k).count() != 1
            }) {
                return Err("string_flag_invalid".into());
            }
            let path = options.flag("--from").ok_or("string_source_required")?;
            let bytes = read_string_file(Path::new(&path))?;
            let mut vault = open_vault(&options)?;
            if vault.get_meta(&name).is_some() { return Err("key_already_exists".into()); }
            vault.set(&name, Kind::Secret, &bytes, &operator_actor())?;
            if !vault.value_matches(&name, &bytes) { return Err("string_verify_failed".into()); }
            println!("vault:{id} [...masked]");
            Ok(())
        }
        "import-provider-keys" => {
            let dir = options
                .flag("--from")
                .map(PathBuf::from)
                .ok_or_else(|| "flag_required:--from".to_string())?;
            let mut vault = open_vault(&options)?;
            let report = migrate::import_keys(&mut vault, &dir, &operator_actor())?;
            for line in report.lines() {
                println!("{line}");
            }
            Ok(())
        }
        "audit" => {
            let sub = options.required(0)?;
            match sub.as_str() {
                "verify" => {
                    let vault = open_vault(&options)?;
                    match vault.verify_audit() {
                        Ok(count) => {
                            println!("audit: verified {count} lines");
                            Ok(())
                        }
                        Err(error) => Err(error.reason().to_string()),
                    }
                }
                "tail" => {
                    let lines = options
                        .flag("--lines")
                        .and_then(|value| value.parse::<usize>().ok())
                        .unwrap_or(20);
                    let vault = open_vault(&options)?;
                    let log = vault.audit_lines();
                    for line in log.iter().skip(log.len().saturating_sub(lines)) {
                        println!("{line}");
                    }
                    Ok(())
                }
                other => Err(format!("audit_subcommand_unknown:{other}")),
            }
        }
        "fleet" => fleet_command(&options),
        other => Err(format!("subcommand_unknown:{other}")),
    }
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis() as i64)
        .unwrap_or(0)
}

/// A new file only this user reads (a fleet bundle is ciphertext, but still nobody else's business).
/// `create_new` (O_CREAT|O_EXCL): an existing path - a file with its own mode, or a symlink, dangling or
/// not - is refused rather than truncated or followed, so the 0600 mode is always the one the file has.
fn write_private(path: &Path, bytes: &[u8]) -> Result<(), String> {
    use std::io::Write;
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(path).map_err(|error| match error.kind() {
        std::io::ErrorKind::AlreadyExists => format!("bundle_exists:{} (an existing path is never overwritten)", path.display()),
        kind => format!("bundle_write:{kind}"),
    })?;
    if let Err(error) = file.write_all(bytes).and_then(|_| file.sync_all()) {
        drop(file);
        let _ = std::fs::remove_file(path);
        return Err(format!("bundle_write:{}", error.kind()));
    }
    Ok(())
}

fn now_s() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs() as i64)
        .unwrap_or(0)
}

/// `wa vault fleet ...` (docs/VAULT.md "Fleet SSH recovery"). Prints names, endpoints, fingerprints and
/// public lines; the private halves stay sealed in `ssh/<node>`.
fn send_provider_share(peer: &str, bundle: &str, sender: &str) -> Result<String, String> {
    fleet::valid_node(sender)?;
    let exe = std::env::current_exe().map_err(|_| "share_delivery_unavailable".to_string())?;
    // Stream the sealed JSON: Termux has neither a system /tmp nor a ~/.local/bin install.
    let quoted = bundle.replace('\'', "'\\''");
    let command = format!(
        r#"bin="$HOME/.local/bin/wa"; [ -x "$bin" ] || bin=wa; printf '%s' '{quoted}' | "$bin" vault provider import - --from '{sender}'"#
    );
    let args = serde_json::json!({"command": command}).to_string();
    let output = std::process::Command::new(&exe)
        .args(["call", peer, "bash", &args])
        .output()
        .map_err(|_| "share_delivery_unavailable".to_string())?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    let last = stdout.lines().rev().find(|line| line.trim_start().starts_with('{'))
        .ok_or_else(|| "share_delivery_unreadable".to_string())?;
    let value: serde_json::Value = serde_json::from_str(last).map_err(|_| "share_delivery_unreadable".to_string())?;
    if value.get("error").is_some_and(|e| !e.is_null()) {
        return Err(format!("share_delivery_refused:{}", value["error"].as_str().unwrap_or("remote")));
    }
    if value["ok"].as_bool() != Some(true) || value["process_exit_code"].as_i64().unwrap_or(1) != 0 {
        return Err("share_delivery_failed".into());
    }
    Ok(value["stdout"].as_str().unwrap_or("").trim().to_string())
}

fn provider_command(options: &Flags) -> Result<(), String> {
    let sub = options.positional.first().cloned().unwrap_or_default();
    match sub.as_str() {
        "" | "help" => {
            println!("usage: wa vault provider list | share <key> --to <node> [--out <file>] | import <file|-> --from <node>");
            Ok(())
        }
        "list" => {
            let vault = open_vault(options).map_err(|error| format!("vault_sealed:{error}"))?;
            for item in crate::broker::provider_list(&vault)? {
                println!("{}", serde_json::to_string(&item).map_err(|_| "provider_encode".to_string())?);
            }
            Ok(())
        }
        "share" => {
            let selector = options.positional.get(1).cloned().ok_or_else(|| "argument_required:key".to_string())?;
            let peer = options.flag("--to").ok_or_else(|| "flag_required:--to".to_string())?;
            let roster = fleet::Roster::read_signed()?;
            let me = fleet_sync::NodeKey::load();
            let mut vault = open_vault(options).map_err(|error| format!("vault_sealed:{error}"))?;
            let bundle = crate::broker::provider_share(&mut vault, &roster, me, &selector, &peer, &operator_actor(), now_ms())?;
            let text = serde_json::to_string(&bundle).map_err(|_| "bundle_encode".to_string())?;
            if let Some(out) = options.flag("--out") {
                write_private(Path::new(&out), text.as_bytes())?;
                println!("{selector}: sealed for {peer} -> {out} (encrypted; on {peer}: wa vault provider import <file> --from {})", roster.local_name);
            } else {
                let reply = send_provider_share(&peer, &text, &roster.local_name)?;
                println!("{selector}: shared with {peer}: {reply}");
            }
            Ok(())
        }
        "import" => {
            let path = options.positional.get(1).cloned().ok_or_else(|| "argument_required:file".to_string())?;
            let from = options.flag("--from").ok_or_else(|| "flag_required:--from".to_string())?;
            let text = if path == "-" {
                let mut body = String::new();
                std::io::stdin().read_to_string(&mut body).map_err(|error| format!("bundle_unreadable:{error}"))?;
                body
            } else {
                std::fs::read_to_string(&path).map_err(|error| format!("bundle_unreadable:{}", error.kind()))?
            };
            let roster = fleet::Roster::read_signed()?;
            let me = fleet_sync::NodeKey::load();
            let mut vault = open_vault(options).map_err(|error| format!("vault_sealed:{error}"))?;
            println!("{}", crate::broker::provider_import(&mut vault, &roster, me, &text, &from, &operator_actor(), now_ms())?);
            Ok(())
        }
        other => Err(format!("provider_subcommand_unknown:{other}")),
    }
}

fn fleet_command(options: &Flags) -> Result<(), String> {
    let sub = options.positional.first().cloned().unwrap_or_default();
    let arg = |index: usize| options.positional.get(index).cloned().ok_or_else(|| "argument_required".to_string());
    match sub.as_str() {
        "" | "help" => {
            println!("{FLEET_USAGE}");
            Ok(())
        }
        "enroll" => {
            let node = arg(1)?;
            let host = options.flag("--host").ok_or_else(|| "flag_required:--host".to_string())?;
            let user = options.flag("--user").ok_or_else(|| "flag_required:--user".to_string())?;
            let port = match options.flag("--port") {
                Some(text) => text.parse::<u16>().map_err(|_| "port_invalid".to_string())?,
                None => 22,
            };
            let roster = fleet::Roster::read()?;
            let mut vault = open_vault(options).map_err(|error| format!("vault_sealed:{error}"))?;
            let request = fleet::EnrollRequest { node, host, user, port, allow_classical_kex: options.has("--allow-classical-kex") };
            for line in fleet::enroll(&mut vault, &roster, &request, &operator_actor(), now_s())? {
                println!("{line}");
            }
            Ok(())
        }
        "list" => {
            let mut vault = open_vault(options).map_err(|error| format!("vault_sealed:{error}"))?;
            for line in fleet::list(&mut vault)? {
                println!("{line}");
            }
            Ok(())
        }
        "grant" => {
            let (guest, target) = (arg(1)?, arg(2)?);
            let roster = fleet::Roster::read()?;
            let mut vault = open_vault(options).map_err(|error| format!("vault_sealed:{error}"))?;
            println!("{}", fleet::grant(&mut vault, &roster, &guest, &target, &operator_actor(), now_s())?);
            Ok(())
        }
        "revoke" => {
            let (guest, target) = (arg(1)?, arg(2)?);
            let roster = fleet::Roster::read()?;
            let mut vault = open_vault(options).map_err(|error| format!("vault_sealed:{error}"))?;
            for line in fleet::revoke(&mut vault, &roster, &guest, &target, &operator_actor())? {
                println!("{line}");
            }
            Ok(())
        }
        "remove" => {
            let node = arg(1)?;
            let mut vault = open_vault(options).map_err(|error| format!("vault_sealed:{error}"))?;
            println!("{}", fleet::remove(&mut vault, &node, &operator_actor())?);
            Ok(())
        }
        "share-string" | "import-string" => {
            use std::io::Read;
            let id = arg(1)?;
            let sharing = sub == "share-string";
            let direction = if sharing { "--to" } else { "--from" };
            let peer = options.flag(direction).ok_or_else(|| format!("flag_required:{direction}"))?;
            let path = if sharing { options.flag("--out").ok_or("flag_required:--out")? } else { arg(2)? };
            if options.has("--allow-classical-v1") || options.has("--allow-classical-kex") || options.has("--revoke") {
                return Err("string_flag_invalid".into());
            }
            let roster = fleet::Roster::read_signed()?;
            let me = fleet_sync::NodeKey::load()?;
            let mut vault = open_vault(options)?;
            let actor = operator_actor();
            if sharing {
                let bundle = fleet_sync::share_string(&mut vault, &roster, &me, &id, &peer, &actor, now_ms())?;
                write_private(Path::new(&path), &serde_json::to_vec(&bundle).map_err(|_| "bundle_encode")?)?;
                println!("sealed string/{id} for {peer}");
            } else {
                let mut text = String::new();
                std::fs::File::open(path).map_err(|_| "bundle_unreadable")?
                    .take(fleet_sync::MAX_BUNDLE as u64 + 1).read_to_string(&mut text).map_err(|_| "bundle_unreadable")?;
                fleet_sync::import_string(&mut vault, &roster, &me, &id, &peer, &text, &actor)?;
                println!("imported string/{id} from {peer}");
            }
            Ok(())
        }
        "share" => {
            let node = arg(1)?;
            let peer = options.flag("--to").ok_or_else(|| "flag_required:--to".to_string())?;
            let out = options.flag("--out").map(PathBuf::from).ok_or_else(|| "flag_required:--out".to_string())?;
            let roster = fleet::Roster::read_signed()?;
            let me = fleet_sync::NodeKey::load();
            let mut vault = open_vault(options).map_err(|error| format!("vault_sealed:{error}"))?;
            let mut deliver = |bundle: &fleet_sync::Bundle| {
                let text = serde_json::to_string(bundle).map_err(|_| "bundle_encode".to_string())?;
                write_private(&out, text.as_bytes())
            };
            let (_, lines) = fleet_sync::share(
                &mut vault,
                &roster,
                me,
                &node,
                &peer,
                options.has("--revoke"),
                &operator_actor(),
                now_ms(),
                &mut deliver,
            )?;
            for line in lines {
                println!("{line}");
            }
            println!("bundle: {} (encrypted; on {peer}: wa vault fleet import <file>)", out.display());
            Ok(())
        }
        "import" => {
            let path = arg(1)?;
            let text = std::fs::read_to_string(&path).map_err(|error| format!("bundle_unreadable:{}", error.kind()))?;
            let roster = fleet::Roster::read_signed()?;
            let me = fleet_sync::NodeKey::load();
            let mut vault = open_vault(options).map_err(|error| format!("vault_sealed:{error}"))?;
            let imported = fleet_sync::import(&mut vault, &roster, me, &text, options.has("--allow-classical-v1"), &operator_actor())?;
            if let Some(warning) = imported.warning {
                eprintln!("{warning}");
            }
            println!("{}", imported.line);
            Ok(())
        }
        "pq-key" => {
            let roster = fleet::Roster::read_signed()?;
            let doc = fleet_sync::pq_key(&roster, fleet_sync::NodeKey::load(), now_ms())?;
            let text = serde_json::to_string(&doc).map_err(|_| "pq_key_encode".to_string())?;
            match options.flag("--out").map(PathBuf::from) {
                Some(out) => {
                    write_private(&out, text.as_bytes())?;
                    println!("pq-key: {} (ML-KEM-768 public key of {}, signed by its node key; on a sending master: wa vault fleet pq-pin <file>)", out.display(), doc.node);
                }
                None => println!("{text}"),
            }
            Ok(())
        }
        "pq-pin" => {
            let path = arg(1)?;
            let text = std::fs::read_to_string(&path).map_err(|error| format!("pq_key_unreadable:{}", error.kind()))?;
            let roster = fleet::Roster::read_signed()?;
            let mut vault = open_vault(options).map_err(|error| format!("vault_sealed:{error}"))?;
            println!("{}", fleet_sync::pq_pin(&mut vault, &roster, &text, &operator_actor())?);
            Ok(())
        }
        // A PROOF FROM ANOTHER NODE (land-free-fleet item 3): signed with this node.key, trusted only against the
        // fleet-key-signed mesh roster (crate::fleet_proof). Neither opens the vault.
        "sign-proof" => {
            let from = options.flag("--from").ok_or_else(|| "flag_required:--from".to_string())?;
            let record = std::fs::read_to_string(&from).map_err(|error| format!("proof_record_unreadable:{}", error.kind()))?;
            let roster = fleet::Roster::read_signed()?;
            let me = fleet_sync::NodeKey::load()?;
            let proof = crate::fleet_proof::sign(&roster, &me, record.trim_end())?;
            let text = serde_json::to_string(&proof).map_err(|_| "proof_encode".to_string())?;
            match options.flag("--out") {
                Some(out) => write_private(Path::new(&out), text.as_bytes())?,
                None => println!("{text}"),
            }
            Ok(())
        }
        "verify-proof" => {
            let path = arg(1)?;
            let text = std::fs::read_to_string(&path).map_err(|error| format!("proof_unreadable:{}", error.kind()))?;
            let roster = fleet::Roster::read_signed()?;
            let record = crate::fleet_proof::verify(&roster, &text)?;
            println!("{record}");
            Ok(())
        }
        "authorize" => {
            let line = options.flag("--line").ok_or_else(|| "flag_required:--line".to_string())?;
            let file = match options.flag("--file") {
                Some(path) => PathBuf::from(path),
                None => PathBuf::from(std::env::var("HOME").map_err(|_| "home_unset".to_string())?)
                    .join(".ssh")
                    .join("authorized_keys"),
            };
            println!("{}", fleet::authorize(&line, &file)?);
            Ok(())
        }
        other => Err(format!("fleet_subcommand_unknown:{other}")),
    }
}

/// `wa ssh <node> [-- <cmd>]`. Masters only, unless the operator recorded a grant for this guest and
/// this target. Exit code: ssh's own after an authenticated session; 255 for a named refusal.
pub fn run_ssh(args: &[String]) -> Option<i32> {
    let mut rest = args;
    if rest.first().map(String::as_str) == Some("ssh") {
        rest = &rest[1..];
    }
    let (head, command) = match rest.iter().position(|arg| arg == "--") {
        Some(index) => (&rest[..index], &rest[index + 1..]),
        None => (rest, &rest[rest.len()..]),
    };
    match ssh_dispatch(head, command) {
        Ok(code) => Some(code),
        Err(error) => {
            eprintln!("wa ssh: {error}");
            Some(255)
        }
    }
}

fn ssh_dispatch(head: &[String], command: &[String]) -> Result<i32, String> {
    let options = Flags::parse(head)?;
    let node = options.command.clone();
    if node.is_empty() || node == "help" || node == "-h" || options.has("--help") {
        println!("{SSH_USAGE}");
        return Ok(0);
    }
    let roster = fleet::Roster::read()?;
    let mut vault = if roster.is_master() {
        open_vault(&options).map_err(|error| format!("vault_sealed:{error}"))?
    } else {
        // A guest reaches nothing by default: only a recorded grant for (this guest, this target) in its
        // own vault opens the door, and a guest whose vault cannot even be opened holds no grant.
        let refusal = || format!("guest_no_ssh:{} (no operator grant for {} -> {node}; masters run wa ssh)", roster.local_name, roster.local_name);
        let mut vault = open_vault(&options).map_err(|_| refusal())?;
        let registry = fleet::load(&mut vault).map_err(|_| refusal())?;
        if !registry.granted(&roster.local_name, &node) {
            return Err(refusal());
        }
        vault
    };
    crate::ssh::connect(&mut vault, &node, command, &operator_actor())
}

const SSH_USAGE: &str = "\
usage: wa ssh <node> [-- <command> ...]

Reach <node> through its fleet recovery entry (ssh/<node>), by reference: a per-run ssh-agent,
only SSH_AUTH_SOCK reaches ssh, IdentitiesOnly=yes, the pinned host key, the agent killed after.
KEX is pinned to mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com
unless the entry was enrolled with --allow-classical-kex (each such use prints one WARNING line).
The first line (stderr) is the negotiated kex and key type, from ssh's own debug log.

Masters only. A guest is refused (guest_no_ssh) unless the operator recorded a grant:
  wa vault fleet grant <guest> <target>     (wa vault fleet revoke <guest> <target> to remove it)

Refusals by name: fleet_entry_missing, endpoint_unknown, vault_sealed, kex_not_post_quantum,
guest_no_ssh, host_key_mismatch, auth_refused, unreachable, roster_unavailable.";

const FLEET_USAGE: &str = "\
usage: wa vault fleet <command>

  enroll <node> --host <h> --user <u> [--port <p>] [--allow-classical-kex]
                     masters (or a guest holding a grant for <node>): probe the target's KEX,
                     host key and signature algorithms, make the recovery keypair(s) inside
                     the vault (ssh/<node>: ssh-mldsa44-ed25519 when ssh-keygen supports it,
                     plus ssh-ed25519), print the public authorized_keys line(s)
  list               node, role, endpoint, kex policy, key types, fingerprints, enrolled_at,
                     which masters hold it, grants - never a value
  grant <guest> <target> | revoke <guest> <target>
  remove <node>      delete ssh/<node> and its record
  pq-key [--out <file>]
                     masters: this node's ML-KEM-768 public key, signed by its node.key
  pq-pin <file>      pin a master's pq-key after checking the signer is the roster's key for it
  share-string <id> --to <master> --out <file>
  import-string <id> <file> --from <master>
  share <node> --to <master> --out <file> [--revoke]
                     masters only: seal ssh/<node> and its record for one verified master
                     (hybrid KEM: its roster mesh key as X25519 + its pinned ML-KEM-768 key;
                     signed with this node.key) - or, with --revoke, a signed revocation.
                     Refused: guest_not_vault_member, peer_pq_key_unpinned, peer_pq_key_stale
  import <file> [--allow-classical-v1]
                     on that master: verify sender (roster master + key) and signature, open
                     with this node.key, re-seal in this vault - or apply the revocation.
                     Idempotent; refusals by name (bundle_tampered, bundle_not_for_this_node,
                     bundle_sender_unverified, bundle_superseded, bundle_classical_v1); a v1
                     (X25519-only) bundle needs --allow-classical-v1 and prints a WARNING
  sign-proof --from <record.json> [--out <file>]
                     sign a proof record with this node.key (wa-proof-v1); refused unless this
                     node.key is the signed mesh roster's key for this node
  verify-proof <file>
                     print the record of a remote proof, or refuse by name: the signer must be a
                     master in the fleet-key-signed mesh roster and the signature its key's
                     (proof_bad_signature, proof_key_mismatch, proof_node_not_master, ...)
  authorize --line '<public line>' [--file <authorized_keys>]
                     on the target: append one marked line once (default ~/.ssh/authorized_keys)";

const USAGE: &str = "\
usage: wa vault <command> [--dir <vault-dir|$WASM_AGENT_VAULT_DIR>] [--policy <policy.json>]

The node's own `wa vault` defaults --dir to <home>/.wasm-agent/vault. The standalone
`wa-vault` binary requires it: an unset directory is a refusal, never a guess.

  status                      where the vault is, its key slots and whether the keyring key
                              survived (never a value; does not unlock or create anything)
  ensure [--check] [--json]   ensure durable protection; --check never writes. owner_required
                              means present, NOT verified. Never prompts or emits a secret.
  init [--no-recovery]        create a vault: keyring + tpm2 (where available) + a recovery
                              code printed ONCE; --no-recovery requires another durable slot
  migrate-keyring [--recovery-code] [--stdin]  Verify human recovery and migrate this Linux vault
  unlock [--recovery-code] [--stdin]
                              open with a passphrase (or recovery code) from the terminal or
                              stdin and re-seed the keyring slot
  recover --recovery-code     the same, with the recovery code
  lock                        drop this vault's keyring key (what a reboot does); refused
                              when no durable slot exists
  slot list | slot add tpm2|host|file|passphrase|recovery|keyring | slot remove <id>
  reinit --i-understand-the-old-entries-are-lost
                              only for a vault whose keyring key is lost with no other slot:
                              moves it aside (never deletes) and creates a fresh one
  list                        names and metadata (never a value)
  show <name>                 one entry's metadata
  set <name> [--kind secret|ed25519] [--from <path>|--stdin]
  rotate <name> [--from <path>|--stdin]
  delete <name>
  reveal <name>               print the value (the only command that does)
  public-key <name>           the ed25519 public key of an ed25519 entry
  sign <name> [--from <path>|--stdin]
  import-ed25519 <name> --from <path> [--shred]
                              a 32-byte seed, 64 hex characters, or the pkcs8 hex that
                              `wa fleet keygen` and node.key hold; --shred zeroes and
                              removes the source after the entry verified, and the audit
                              chain records that it did
  import-string <name> --from <path>   create a sealed /vault string; no overwrite or echo
  import-provider-keys --from <keys-dir>
  provider list               provider credentials in the one vault (names/metadata only)
  provider share <key> --to <node> [--out <file>]
                              share opencode-go | anthropic-api | mcp:<name> on demand;
                              no --out delivers it over the node's mesh call
  provider import <file|-> --from <node>
                              verify and import a shared provider credential
  audit verify | audit tail [--lines N]
  fleet ...                   fleet SSH recovery entries (wa vault fleet help)";

/// Private local operator bridge. No caller-selected vault, actor or output path.
pub fn control_string(request: &serde_json::Value) -> Result<serde_json::Value, String> {
    static CONTROL: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _guard = CONTROL.lock().map_err(|_| "vault_locked")?;
    let mut vault = open_vault(&Flags::parse(&[])?).map_err(|_| "vault_unavailable")?;
    if request["action"].as_str().is_some_and(|a| a.starts_with("mask_")) {
        return crate::masking::control(&mut vault, &operator_actor(), request);
    }
    fleet_sync::string_control(&mut vault, &operator_actor(), request)
}

// No value in argv, diagnostics or stdout. Preserve final newlines (not read_value).
fn read_string_file(path: &Path) -> Result<zeroize::Zeroizing<Vec<u8>>, String> {
    let bytes = read_regular_file(path)?;
    fleet_sync::check_string(&bytes)?;
    Ok(bytes)
}

// Shared bounded reader for private imports and the transitional legacy mask index.
pub(crate) fn read_regular_file(path: &Path) -> Result<zeroize::Zeroizing<Vec<u8>>, String> {
    const LIMIT: u64 = 1024 * 1024;
    let refused = "string_source_invalid";
    let meta = path.symlink_metadata().map_err(|_| refused)?;
    if !meta.is_file() || meta.len() > LIMIT { return Err(refused.into()); }
    let file = std::fs::File::open(path).map_err(|_| refused)?;
    let opened = file.metadata().map_err(|_| refused)?;
    if !opened.is_file() { return Err(refused.into()); }
    #[cfg(unix)] {
        use std::os::unix::fs::MetadataExt;
        if (meta.dev(), meta.ino()) != (opened.dev(), opened.ino()) { return Err(refused.into()); }
    }
    let mut bytes = zeroize::Zeroizing::new(Vec::with_capacity(opened.len().min(LIMIT) as usize));
    file.take(LIMIT + 1).read_to_end(&mut bytes).map_err(|_| refused)?;
    if bytes.len() as u64 > LIMIT { return Err(refused.into()); }
    Ok(bytes)
}

fn operator_actor() -> Actor {
    let user = std::env::var("USERNAME")
        .or_else(|_| std::env::var("USER"))
        .unwrap_or_else(|_| "operator".to_string());
    Actor::Operator(user)
}

/// Read a value from `--from`/`--stdin`. There is no third way, on purpose.
fn read_value(options: &Flags) -> Result<Vec<u8>, String> {
    let bytes = match (options.flag("--from"), options.has("--stdin")) {
        (Some(path), _) => std::fs::read(&path).map_err(|error| format!("read_value:{error}"))?,
        (None, true) => {
            let mut buffer = Vec::new();
            std::io::stdin()
                .read_to_end(&mut buffer)
                .map_err(|error| format!("read_stdin:{error}"))?;
            buffer
        }
        (None, false) => return Err("value_required:--from <path> or --stdin".to_string()),
    };
    // A trailing newline from an editor or a pipe is not part of the value; anything else is.
    Ok(match bytes.strip_suffix(b"\n") {
        Some(stripped) => stripped.to_vec(),
        None => bytes,
    })
}

/// Overwrite the source with zeros before removing it. This is `--shred`'s documented "best effort":
/// on a copy-on-write filesystem or an SSD's wear levelling the original blocks may still hold the
/// bytes, and saying so is more useful than implying a guarantee the platform cannot give.
pub(crate) fn shred(path: &Path) -> Result<(), String> {
    let length = std::fs::metadata(path).map_err(|error| format!("shred_stat:{error}"))?.len();
    {
        use std::io::{Seek, SeekFrom, Write};
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .open(path)
            .map_err(|error| format!("shred_open:{error}"))?;
        file.seek(SeekFrom::Start(0)).map_err(|error| format!("shred_seek:{error}"))?;
        let zeros = vec![0u8; 4096.min(length.max(1) as usize)];
        let mut written = 0u64;
        while written < length {
            let chunk = (length - written).min(zeros.len() as u64) as usize;
            file.write_all(&zeros[..chunk]).map_err(|error| format!("shred_write:{error}"))?;
            written += chunk as u64;
        }
        file.sync_all().map_err(|error| format!("shred_sync:{error}"))?;
    }
    std::fs::remove_file(path).map_err(|error| format!("shred_remove:{error}"))
}

fn vault_dir(options: &Flags) -> Result<PathBuf, String> {
    if let Some(dir) = options.flag("--dir") {
        return Ok(PathBuf::from(dir));
    }
    match std::env::var(DIR_ENV) {
        Ok(dir) if !dir.trim().is_empty() => Ok(PathBuf::from(dir)),
        _ => Err(format!("vault_dir_unset: pass --dir or set {DIR_ENV}")),
    }
}

fn open_keystore(options: &Flags) -> Result<(Arc<wa_keystore::Keystore>, PathBuf), String> {
    let dir = vault_dir(options)?;
    let mut keystore = wa_keystore::Keystore::open(&wa_keystore::Options::from_env(&dir))
        .map_err(|error| error.reason().to_string())?;
    keystore.ensure_root().map_err(|error| error.reason().to_string())?;
    // ONE line, once per command, and only when the protection that was taken is not the one this host
    // would have preferred: `keystore_keyring_refused:edquot, using the passphrase file` when the uid's
    // kernel-keyring quota is spent (the machine state that failed three vault rows inside the fast path,
    // 13/11), or `keystore_protection_from_file:passphrase, …` when the root file on disk decided instead
    // of the environment. A downgrade an operator cannot see is a downgrade nobody can fix.
    if let Some(note) = keystore.note() {
        eprintln!("vault: {note}");
    }
    Ok((Arc::new(keystore), dir))
}

/// `wa vault status`: read without unlocking or creating anything, so it answers on a locked vault too.
fn status_command(options: &Flags) -> Result<(), String> {
    let dir = vault_dir(options)?;
    let inspection = wa_keystore::Keystore::inspect(&wa_keystore::Options::from_env(&dir))
        .map_err(|error| error.reason().to_string())?;
    println!("vault: {}", dir.display());
    println!("root: {}", if inspection.root { "present" } else { "missing" });
    if let Some(protection) = inspection.protection {
        println!("protection: {}", protection.as_str());
    }
    if !inspection.root {
        println!("next: wa vault init");
        return Ok(());
    }
    println!("keyring key: {}", inspection.keyring_key);
    println!("tpm2: {}", inspection.tpm2);
    for state in &inspection.slots {
        let slot = &state.slot;
        println!(
            "slot {}\t{}\t{}\tcreated {}\tlast_used {}",
            slot.id,
            slot.kind.as_str(),
            state.state,
            slot.created,
            slot.last_used
        );
    }
    println!("durable slots: {} (automatic: {})", inspection.durable, inspection.automatic_durable);
    if let Some(advice) = keyring_advice(&inspection.keyring_key, inspection.durable, inspection.automatic_durable) {
        println!("{advice}");
    }
    Ok(())
}

fn keyring_advice(state: &str, durable: usize, automatic: usize) -> Option<&'static str> {
    match (state, durable, automatic) {
        ("lost", 0, _) => Some("LOCKED: vault_keyring_lost_no_durable_slot - the entries cannot be opened; see wa vault reinit --i-understand-the-old-entries-are-lost"),
        ("lost", _, 0) => Some("LOCKED: vault_locked_after_reboot - use the enrolled passphrase (wa vault unlock) or recovery code (wa vault recover --recovery-code)"),
        ("lost", _, _) => Some("keyring: lost; the next open will try automatic slots; re-seeding requires a successful open"),
        ("present", 0, _) => Some("WARNING: only the volatile keyring slot protects this vault - the next reboot locks it for good. Run: wa vault slot add recovery"),
        (_, 0, _) => Some("WARNING: no durable slot; check keyring access before rebooting"),
        _ => None,
    }
}

#[test]
fn lost_key_status_does_not_suggest_adding_slots() {
    let lost = keyring_advice("lost", 0, 0).unwrap();
    assert!(lost.contains("reinit") && !lost.contains("slot add"));
    assert!(keyring_advice("present", 0, 0).unwrap().contains("slot add recovery"));
    assert!(!keyring_advice("lost", 1, 0).unwrap().contains("reinit"));
    assert!(keyring_advice("lost", 1, 1).unwrap().contains("try automatic"));

}

/// Read a passphrase or recovery code: from stdin (`--stdin`, or whenever stdin is not a terminal), or
/// from the terminal with echo off. Never an argument, never an environment variable for a code.
fn read_secret(options: &Flags, what: &str, confirm: bool) -> Result<zeroize::Zeroizing<String>, String> {
    use std::io::{BufRead, IsTerminal};
    let read_line = || -> Result<zeroize::Zeroizing<String>, String> {
        let mut line = zeroize::Zeroizing::new(String::new());
        std::io::stdin().lock().read_line(&mut line).map_err(|error| format!("read_stdin:{error}"))?;
        let trimmed = zeroize::Zeroizing::new(line.trim_end_matches(['\r', '\n']).to_string());
        Ok(trimmed)
    };
    if options.has("--stdin") || !std::io::stdin().is_terminal() {
        let value = read_line()?;
        if value.is_empty() {
            return Err(format!("{what}_missing"));
        }
        return Ok(value);
    }
    let prompt = |label: &str| -> Result<zeroize::Zeroizing<String>, String> {
        eprint!("{label}: ");
        echo(false);
        let value = read_line();
        echo(true);
        eprintln!();
        value
    };
    let value = prompt(what)?;
    if value.is_empty() {
        return Err(format!("{what}_missing"));
    }
    if confirm && *prompt(&format!("{what} (again)"))? != *value {
        return Err(format!("{what}_mismatch"));
    }
    Ok(value)
}

/// Terminal echo on/off around a prompt (`stty` on the controlling terminal).
fn echo(on: bool) {
    #[cfg(unix)]
    {
        if let Ok(tty) = std::fs::File::open("/dev/tty") {
            let _ = std::process::Command::new("stty").arg(if on { "echo" } else { "-echo" }).stdin(tty).status();
        }
    }
    #[cfg(not(unix))]
    {
        let _ = on;
    }
}

fn keystore_error(error: wa_keystore::Error) -> String {
    error.reason().to_string()
}

fn print_note(keystore: &wa_keystore::Keystore) {
    if let Some(note) = keystore.note() {
        eprintln!("vault: {note}");
    }
}

fn print_slots(keystore: &wa_keystore::Keystore) {
    for slot in keystore.slots() {
        println!("slot {}\t{}", slot.id, slot.kind.as_str());
    }
}

/// The one place a recovery code is printed, once, at the moment it is created.
fn print_recovery(dir: &Path, added: &wa_keystore::Added) {
    if let Some(code) = &added.recovery_code {
        println!("RECOVERY CODE for {} (shown ONCE - write it down and keep it offline; it is stored nowhere):", dir.display());
        println!("    {code}");
        println!("recovery slot: {}", added.slot.id);
    }
}

fn has_root(dir: &Path) -> bool {
    dir.join(wa_keystore::ROOT_FILE).exists() || dir.join(wa_keystore::MANIFEST_FILE).exists()
}

/// A fresh vault in `dir`: keyring + tpm2 (where it round-trips) + a recovery code unless `--no-recovery`.
fn create_vault(options: &Flags, dir: &Path) -> Result<(), String> {
    let mut keystore =
        wa_keystore::Keystore::open(&wa_keystore::Options::from_env(dir)).map_err(keystore_error)?;
    let recovery = if options.has("--no-recovery") {
        keystore.ensure_root().map_err(keystore_error)?;
        None
    } else {
        Some(keystore.create_with_recovery().map_err(keystore_error)?)
    };
    print_note(&keystore);
    println!("vault: {} created", dir.display());
    print_slots(&keystore);
    if let Some(added) = &recovery {
        print_recovery(dir, added);
    }
    Ok(())
}

fn init_command(options: &Flags) -> Result<(), String> {
    let dir = vault_dir(options)?;
    crate::ensure::check_path(&dir)?;
    wa_host_support::paths::private_dir(&dir);
    crate::ensure::has_material(&dir)?;
    let _lease = FileStore::exclusive(dir.clone())?;
    if crate::ensure::has_material(&dir)? {
        return Err(format!("vault_exists: {} already has a root key; use wa vault slot add", dir.display()));
    }
    create_vault(options, &dir)
}

/// Open the vault, with a human secret when the automatic slots cannot; re-seed (or create) the keyring slot.
fn unlock_command(options: &Flags, recovery: bool) -> Result<(), String> {
    let dir = vault_dir(options)?;
    if !has_root(&dir) {
        return Err("vault_missing: run wa vault init".to_string());
    }
    let _lease = FileStore::exclusive(dir.clone())?;
    let automatic = if recovery { None } else { wa_keystore::Keystore::open(&wa_keystore::Options::from_env(&dir)).ok() };
    let mut keystore = match automatic {
        Some(keystore) => keystore,
        None => {
            let what = if recovery { "recovery code" } else { "passphrase" };
            let secret = read_secret(options, what, false)?;
            let mut base = wa_keystore::Options::from_env(&dir);
            base.passphrase = None;
            let options = if recovery {
                base.with_recovery_code(secret.as_str())
            } else {
                base.with_passphrase(secret.as_str())
            };
            wa_keystore::Keystore::open(&options).map_err(keystore_error)?
        }
    };
    print_note(&keystore);
    let by = keystore.opened_by().unwrap_or("?").to_string();
    if !keystore.slots().iter().any(|slot| slot.kind == wa_keystore::SlotKind::Keyring) {
        match keystore.add_slot(wa_keystore::SlotRequest::Keyring) {
            Ok(added) => println!("keyring slot added: {}", added.slot.id),
            Err(error) => eprintln!("vault: keyring_slot_not_added:{}", error.reason()),
        }
    }
    if keystore.reseeded() {
        println!("unlocked: opened by {by}; the keyring slot was re-seeded");
    } else {
        println!("unlocked: opened by {by}");
    }
    Ok(())
}

fn lock_command(options: &Flags) -> Result<(), String> {
    let _lease = FileStore::exclusive(vault_dir(options)?)?;
    let (keystore, _) = open_keystore(options)?;
    let dropped = keystore.forget_keyring_key().map_err(keystore_error)?;
    println!("locked: keyring key {}", if dropped { "dropped" } else { "was already absent" });
    Ok(())
}

fn slot_command(options: &Flags) -> Result<(), String> {
    let sub = options.positional.first().cloned().unwrap_or_default();
    match sub.as_str() {
        "" | "list" => status_command(options),
        "add" => {
            let kind = options.positional.get(1).cloned().ok_or_else(|| "argument_required:kind".to_string())?;
            let request = match kind.as_str() {
                "tpm2" => wa_keystore::SlotRequest::Tpm2,
                "host" => wa_keystore::SlotRequest::Host,
                "file" => wa_keystore::SlotRequest::File,
                "keyring" => wa_keystore::SlotRequest::Keyring,
                "recovery" => wa_keystore::SlotRequest::Recovery,
                "passphrase" => wa_keystore::SlotRequest::Passphrase(read_secret(options, "new passphrase", true)?),
                other => return Err(format!("slot_kind_unknown:{other}")),
            };
            let dir = vault_dir(options)?;
            if !has_root(&dir) {
                return Err("vault_missing: run wa vault init".to_string());
            }
            let _lease = FileStore::exclusive(dir.clone())?;
            let mut keystore =
                wa_keystore::Keystore::open(&wa_keystore::Options::from_env(&dir)).map_err(keystore_error)?;
            print_note(&keystore);
            let added = keystore.add_slot(request).map_err(keystore_error)?;
            println!("slot added: {}\t{}", added.slot.id, added.slot.kind.as_str());
            print_recovery(&dir, &added);
            Ok(())
        }
        "remove" => {
            let id = options.positional.get(1).cloned().ok_or_else(|| "argument_required:id".to_string())?;
            let dir = vault_dir(options)?;
            let _lease = FileStore::exclusive(dir.clone())?;
            let mut keystore =
                wa_keystore::Keystore::open(&wa_keystore::Options::from_env(&dir)).map_err(keystore_error)?;
            print_note(&keystore);
            let removed = keystore.remove_slot(&id).map_err(keystore_error)?;
            println!("slot removed: {}\t{}", removed.id, removed.kind.as_str());
            Ok(())
        }
        other => Err(format!("slot_subcommand_unknown:{other}")),
    }
}

/// The way forward for a vault whose only key is gone (avell, 14/12). Never deletes: the old directory is
/// renamed aside, whole. Refused while the vault opens, and while it has any durable slot (then it is
/// recoverable: `wa vault unlock` / `wa vault recover`).
fn reinit_command(options: &Flags) -> Result<(), String> {
    if !options.has("--i-understand-the-old-entries-are-lost") {
        return Err("reinit_refused: pass --i-understand-the-old-entries-are-lost (the old entries stay on disk, moved aside, and cannot be opened)".to_string());
    }
    let dir = vault_dir(options)?;
    if !has_root(&dir) {
        return Err("vault_missing: run wa vault init".to_string());
    }
    let _lease = FileStore::exclusive(dir.clone())?;
    let env = wa_keystore::Options::from_env(&dir);
    let inspection = wa_keystore::Keystore::inspect(&env).map_err(keystore_error)?;
    if inspection.durable > 0 {
        return Err(format!(
            "reinit_refused_durable_slot_exists: this vault has {} durable slot(s); open it with wa vault unlock or wa vault recover --recovery-code",
            inspection.durable
        ));
    }
    let why = match wa_keystore::Keystore::open(&env) {
        Ok(_) => return Err("reinit_refused_vault_opens: this vault is not lost; add durable slots with wa vault slot add".to_string()),
        Err(error) => error.reason().split(':').next().unwrap_or("locked").to_string(),
    };
    let name = dir.file_name().and_then(|name| name.to_str()).unwrap_or("vault").to_string();
    let aside = dir.with_file_name(format!("{name}.lost-{}", now_s()));
    if aside.exists() {
        return Err(format!("reinit_refused_aside_exists:{}", aside.display()));
    }
    std::fs::rename(&dir, &aside).map_err(|error| format!("reinit_move_aside:{error}"))?;
    println!("old vault ({why}) moved aside, not deleted: {}", aside.display());
    init_command(options)
}

fn open_policy(options: &Flags) -> Result<Policy, String> {
    match options.flag("--policy") {
        Some(path) => {
            let text = std::fs::read_to_string(&path).map_err(|error| format!("policy_read:{error}"))?;
            Policy::from_policy_json(&text).map_err(|error| error.to_string())
        }
        None => Ok(Policy::default()),
    }
}

pub fn open_vault(options: &Flags) -> Result<Vault, String> {
    let store = FileStore::exclusive(vault_dir(options)?)?;
    let (keystore, _) = open_keystore(options)?;
    let policy = open_policy(options)?;
    let sealer = keystore.for_namespace("vault");
    let mut vault = Vault::open(
        Box::new(sealer),
        Box::new(store),
        VaultOptions { policy, owner: operator_actor().id(), ..VaultOptions::default() },
    )
    .map_err(|error| error.to_string())?;
    // Rotation's destruction half: a node that never rotates again still destroys old material on the
    // next start.
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs() as i64)
        .unwrap_or(0);
    vault.purge_expired(now).map_err(|error| error.to_string())?;
    Ok(vault)
}

/// The tiny flag reader. `--flag value` and `--flag` (boolean) both work; a positional argument is a
/// value for `required(n)`.
pub struct Flags {
    pub command: String,
    positional: Vec<String>,
    flags: Vec<(String, Option<String>)>,
}

impl Flags {
    pub fn parse(args: &[String]) -> Result<Self, String> {
        let mut command = String::new();
        let mut positional = Vec::new();
        let mut flags: Vec<(String, Option<String>)> = Vec::new();
        let mut index = 0;
        while index < args.len() {
            let argument = &args[index];
            if let Some(name) = argument.strip_prefix("--") {
                if name.is_empty() {
                    return Err("flag_invalid:--".to_string());
                }
                // A boolean flag is one with no following value, or one followed by another flag.
                let next = args.get(index + 1);
                match next {
                    Some(value) if !value.starts_with("--") && !is_flag_name(name) => {
                        flags.push((format!("--{name}"), Some(value.clone())));
                        index += 2;
                    }
                    _ => {
                        flags.push((format!("--{name}"), None));
                        index += 1;
                    }
                }
                continue;
            }
            if command.is_empty() {
                command = argument.clone();
            } else {
                positional.push(argument.clone());
            }
            index += 1;
        }
        Ok(Flags { command, positional, flags })
    }

    pub fn required(&self, index: usize) -> Result<String, String> {
        self.positional
            .get(index)
            .cloned()
            .ok_or_else(|| "argument_required".to_string())
    }

    pub fn has(&self, name: &str) -> bool {
        self.flags.iter().any(|(flag, _)| flag == name)
    }

    pub fn flag(&self, name: &str) -> Option<String> {
        self.flags
            .iter()
            .find(|(flag, _)| flag == name)
            .and_then(|(_, value)| value.clone())
    }
}

#[test]
fn ensure_refuses_ambiguous_arguments_before_resolving_a_vault() {
    for command in ["ensure --dire", "ensure --dir --check", "ensure --chek", "ensure --dir one --dir two", "ensure secret"] {
        let args: Vec<_> = command.split_whitespace().map(str::to_string).collect();
        assert_eq!(dispatch(&args).unwrap_err(), "vault_ensure_arguments_invalid");
    }
}

#[test]
fn string_commands_require_explicit_peers_and_hybrid_delivery() {
    for (command, error) in [
        ("fleet share-string test --out bundle", "flag_required:--to"),
        ("fleet share-string test --to peer", "flag_required:--out"),
        ("fleet import-string test bundle", "flag_required:--from"),
        ("fleet import-string test bundle --from peer --allow-classical-v1", "string_flag_invalid"),
        ("fleet share-string test --to peer --out bundle --revoke", "string_flag_invalid"),
    ] {
        let args: Vec<_> = command.split_whitespace().map(str::to_string).collect();
        assert_eq!(dispatch(&args).unwrap_err(), error);
    }
}

/// Flags that never take a value even when a word follows them.
fn is_flag_name(name: &str) -> bool {
    matches!(
        name,
        "stdin"
            | "shred"
            | "yes"
            | "help"
            | "allow-classical-kex"
            | "allow-classical-v1"
            | "recovery-code"
            | "no-recovery"
            | "i-understand-the-old-entries-are-lost"
    )
}
