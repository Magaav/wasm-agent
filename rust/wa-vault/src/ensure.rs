//! One non-interactive enrollment decision for the node, the installer and the CLI.
//! Only static labels may cross the log / health boundary. Never forward a path,
//! a manifest field, a systemd diagnostic, or a keystore error verbatim.
use crate::store::{FileStore, LOCK_FILE};
use ring::rand::{SecureRandom, SystemRandom};
use std::io::Write;
use std::path::Path;
use wa_keystore::{Durability, Keystore, Options, SlotKind, MANIFEST_FILE, PASSPHRASE_FILE, ROOT_FILE};
use zeroize::Zeroizing;

#[derive(Debug, Clone, Copy, serde::Serialize)]
pub struct Report {
    pub state: &'static str,
    pub action: &'static str,
    pub protection: Option<&'static str>,
    pub provisioned: bool,
    pub verified: bool,
    pub automatic: bool,
    pub next: &'static str,
}

impl Report {
    pub fn pending(state: &'static str, next: &'static str) -> Self {
        Self {
            state,
            action: "none",
            protection: None,
            provisioned: false,
            verified: false,
            automatic: false,
            next,
        }
    }

    fn verified(kind: SlotKind, action: &'static str) -> Self {
        Self {
            state: "ready",
            action,
            protection: Some(kind.as_str()),
            provisioned: true,
            verified: true,
            automatic: kind.automatic(),
            next: "none",
        }
    }
}

const INSPECT: &str = "preserve vault; inspect wa vault status privately";
const INVALID: &str = "vault_invalid";

// A dangling link isn't absence. Refuse non-regular entries before trying to
// open even a manifest or the lease, and don't mint a root over orphaned data.
pub(crate) fn has_material(dir: &Path) -> Result<bool, &'static str> {
    let mut root = false;
    let mut manifest = false;
    let mut other = false;
    let mut slot = false;
    for entry in std::fs::read_dir(dir).map_err(|_| INVALID)? {
        let entry = entry.map_err(|_| INVALID)?;
        if !entry.file_type().map_err(|_| INVALID)?.is_file() {
            return Err(INVALID);
        }
        match entry.file_name().to_str() {
            Some(ROOT_FILE) => root = true,
            Some(MANIFEST_FILE) => manifest = true,
            Some(LOCK_FILE) => (),
            Some(name) if name.starts_with("slot-") => slot = true,
            _ => other = true,
        }
    }
    if (!root && !manifest && other) || (slot && !manifest) {
        return Err("vault_incomplete");
    }
    Ok(root || manifest)
}

pub(crate) fn check_path(dir: &Path) -> Result<(), &'static str> {
    if dir.as_os_str().is_empty()
        || dir
            .components()
            .any(|part| part == std::path::Component::ParentDir)
    {
        return Err(INVALID);
    }
    for path in dir
        .ancestors()
        .take(2)
        .filter(|p| !p.as_os_str().is_empty())
    {
        match path.symlink_metadata() {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => (),
            Ok(meta) if meta.is_dir() => (),
            _ => return Err(INVALID),
        }
    }
    Ok(())
}

fn fallback_passphrase(dir: &Path) -> Result<Zeroizing<String>, &'static str> {
    let path = dir.join(PASSPHRASE_FILE);
    if let Ok(text) = std::fs::read_to_string(&path) {
        let trimmed = text.trim();
        if !trimmed.is_empty() {
            return Ok(Zeroizing::new(trimmed.to_string()));
        }
        return Err("vault_passphrase_invalid");
    }
    let mut bytes = [0u8; 32];
    SystemRandom::new().fill(&mut bytes).map_err(|_| "vault_passphrase_failed")?;
    let value = Zeroizing::new(bytes.iter().map(|b| format!("{b:02x}")).collect::<String>());
    let mut open = std::fs::OpenOptions::new();
    open.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        open.mode(0o600);
    }
    let mut file = open.open(&path).map_err(|_| "vault_passphrase_failed")?;
    file.write_all(value.as_bytes())
        .and_then(|_| file.write_all(b"\n"))
        .and_then(|_| file.sync_all())
        .map_err(|_| "vault_passphrase_failed")?;
    Ok(value)
}

fn resolved_options(options: &Options, dir: &Path) -> Options {
    if options.passphrase.is_some() {
        return options.clone();
    }
    match std::fs::read_to_string(dir.join(PASSPHRASE_FILE)) {
        Ok(text) if !text.trim().is_empty() => {
            let mut found = options.clone();
            found.passphrase = Some(Zeroizing::new(text.trim().to_string()));
            found
        }
        _ => options.clone(),
    }
}

pub fn ensure(options: &Options, repair: bool) -> Report {
    run(options, repair).unwrap_or_else(|state| Report::pending(state, INSPECT))
}

fn run(options: &Options, repair: bool) -> Result<Report, &'static str> {
    let dir = &options.dir;
    check_path(dir)?;
    let missing = Report::pending(
        "missing",
        "run wa vault init privately and save the recovery code offline",
    );
    if !dir.try_exists().map_err(|_| INVALID)? {
        if !repair {
            return Ok(missing);
        }
        wa_host_support::paths::private_dir(dir);
    }
    let mut present = has_material(dir)?;
    // --check never creates even a lock file. A writer always re-reads under
    // the CLI lease: two simultaneous starts cannot create competing roots.
    let _lease = if repair {
        let lease = FileStore::exclusive(dir.clone()).map_err(|_| "vault_busy")?;
        present = has_material(dir)?;
        Some(lease)
    } else {
        None
    };
    if !present {
        if !repair {
            return Ok(missing);
        }
        let mut store = Keystore::open(&resolved_options(options, dir)).map_err(|_| INVALID)?;
        if let Err(error) = store.ensure_root() {
            match error.reason().split(':').next() {
                Some("vault_creation_refused_no_durable_slot" | "keystore_passphrase_missing") => {
                    let passphrase = fallback_passphrase(dir)?;
                    let mut supplied = options.clone();
                    supplied.passphrase = Some(passphrase);
                    let mut store = Keystore::open(&supplied).map_err(|_| INVALID)?;
                    store.ensure_root().map_err(|_| "vault_creation_failed")?;
                }
                _ => return Err("vault_creation_failed"),
            }
        }
    }
    match Keystore::ensure_durable(&resolved_options(options, dir), repair).map_err(|_| "vault_durable_unverified")? {
        Durability::Verified(kind) => Ok(Report::verified(
            kind,
            if present { "none" } else { "created" },
        )),
        Durability::Enrolled(kind) => Ok(Report::verified(kind, "enrolled")),
        Durability::OwnerRequired => Ok(Report {
            provisioned: true,
            ..Report::pending(
                "owner_required",
                "verify saved recovery or passphrase privately with wa vault unlock",
            )
        }),
        Durability::Volatile => Ok(Report::pending(
            "keyring_only",
            "before reboot run wa vault slot add recovery privately and save the code offline",
        )),
        Durability::Locked => Ok(Report::pending("locked", INSPECT)),
    }
}
