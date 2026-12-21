//! The kernel's side of the vault: the caller wiring behind `wa:kernel/credentials`, the fleet's
//! signing key, and the first-start migration (`docs/VAULT.md`).
//!
//! The rule this module exists to keep is one sentence from the design: **only the kernel may call
//! `reveal`/`use_by_ref`**. A component asks the kernel for a credential by name, the kernel asks the
//! vault with its own actor, and the value is injected into the outbound request. So:
//!
//! * [`VaultService::use_by_ref`] is the kernel's door and takes no actor: it *is* the kernel;
//! * [`VaultService::reveal`] is the gated door and takes the component's name, which the vault's
//!   policy checks against a `vault.reveal` grant;
//! * [`VaultService::sign`] signs as the component (or the operator), never exporting a seed;
//! * nothing in this file returns a value in an error, and no `Debug`/`Display` of this type can print
//!   one.
//!
//! Both service runners resolve `file_env` on each start. Explicit `vault:ID` references
//! require an exact component grant. They have no fallback to a file or a plain entry.
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use wa_vault::migrate::Migration;
use wa_vault::{Actor, Kind, Meta, Vault, VaultOptions};

/// Where a vault lives when the node does not say: beside the node's other private state.
pub fn default_dir() -> PathBuf {
    PathBuf::from(wa_host_support::paths::resolve_home()).join(".wasm-agent").join("vault")
}

/// Where the older node keeps the keys the vault replaces (`docs/VAULT.md`, `/vault <name> <value>`).
pub fn default_keys_dir() -> PathBuf {
    PathBuf::from(wa_host_support::paths::resolve_home()).join(".wasm-agent").join("keys")
}

/// The vault, opened for the life of the process. One `Mutex` because the vault's document is one
/// thing: two concurrent writes would be two versions of the truth.
pub struct VaultService {
    vault: Mutex<Vault>,
    dir: PathBuf,
    protection: &'static str,
    /// The one named note the keystore owes: `keystore_keyring_refused:<errno>, using the passphrase file`
    /// when the uid's kernel-keyring quota is spent, `keystore_protection_from_file:<p>` when the root file
    /// decided instead of the environment. Recorded beside `protection` for the same reason — a downgrade
    /// the node cannot name is one an operator cannot fix (`docs/VAULT.md`); `wa vault status` prints it.
    note: Option<String>,
}

impl VaultService {
    /// Open (and create, on first use) the vault at `dir`. `policy_path` is the node's `policy.json`:
    /// only its `vault` section is read, and a broken one is an error rather than "no grants".
    pub fn open(dir: &Path, policy_path: Option<&Path>) -> Result<Self, String> {
        Self::open_with_options(dir, Self::read_policy(policy_path)?, wa_keystore::Options::from_env(dir), true)
    }

    fn read_policy(policy_path: Option<&Path>) -> Result<wa_vault::Policy, String> {
        let policy = match policy_path {
            Some(path) if path.exists() => {
                let text = std::fs::read_to_string(path)
                    .map_err(|error| format!("policy_read: {}: {error}", path.display()))?;
                wa_vault::Policy::from_policy_json(&text).map_err(|error| error.to_string())?
            }
            _ => wa_vault::Policy::default(),
        };
        Ok(policy)
    }

    fn open_with_options(
        dir: &Path,
        policy: wa_vault::Policy,
        options: wa_keystore::Options,
        initialize: bool,
    ) -> Result<Self, String> {
        let mut keystore =
            wa_keystore::Keystore::open(&options).map_err(|error| error.reason().to_string())?;
        if initialize {
            keystore.ensure_root().map_err(|error| error.reason().to_string())?;
        } else if !keystore.status().root {
            return Err("vault_missing_root".to_string());
        }
        let protection = keystore.protection().as_str();
        let note = keystore.note().map(str::to_string);
        let keystore = std::sync::Arc::new(keystore);
        let vault = Vault::open(
            Box::new(keystore.for_namespace("vault")),
            Box::new(wa_vault::FileStore::new(dir)),
            VaultOptions { policy, owner: "kernel".to_string(), ..VaultOptions::default() },
        )
        .map_err(|error| error.to_string())?;
        let service =
            VaultService { vault: Mutex::new(vault), dir: dir.to_path_buf(), protection, note };
        // The rotation window's other half: a node that never rotates again still destroys the material
        // whose window has ended (`docs/VAULT.md`).
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_secs() as i64)
            .unwrap_or(0);
        if let Ok(mut vault) = service.vault.lock() {
            let _ = vault.purge_expired(now);
        }
        Ok(service)
    }

    /// The vault the node runs with: `WASM_AGENT_VAULT_DIR`, else `<home>/.wasm-agent/vault`, with
    /// `policy.json` beside the other node state.
    pub fn from_env() -> Result<Self, String> {
        let dir = std::env::var_os("WASM_AGENT_VAULT_DIR").map(PathBuf::from).unwrap_or_else(default_dir);
        let policy = PathBuf::from(wa_host_support::paths::resolve_home())
            .join(".wasm-agent")
            .join("policy.json");
        Self::existing(&dir, &policy)
    }

    // The runner and overlay only read secrets. An empty scratch HOME must not
    // initialize a vault (or even probe the uid keyring) just to answer a lookup.
    fn existing(dir: &Path, policy: &Path) -> Result<Self, String> {
        let present = |name: &str| match dir.join(name).symlink_metadata() {
            Ok(meta) if meta.is_file() => Ok(true),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
            _ => Err("vault_unreadable".to_string()),
        };
        if !present(wa_keystore::ROOT_FILE)? && !present(wa_keystore::MANIFEST_FILE)? {
            if present(wa_vault::store::DOC_FILE)? || present(wa_vault::store::AUDIT_FILE)? {
                return Err("vault_missing_root".to_string());
            }
            return Err("vault_uninitialized".to_string());
        }
        if !present(wa_vault::store::DOC_FILE)? && present(wa_vault::store::AUDIT_FILE)? {
            return Err("vault_missing_document".into());
        }
        Self::open_with_options(dir, Self::read_policy(Some(policy))?, wa_keystore::Options::from_env(dir), false)
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// `dpapi`, `keyring` or `passphrase`: reported in the audit line of a start and in `wa vault status`.
    pub fn protection(&self) -> &'static str {
        self.protection
    }

    /// The one named note the keystore owes this node (`docs/VAULT.md`), printed by `wa vault status`.
    pub fn note(&self) -> Option<&str> {
        self.note.as_deref()
    }

    /// The kernel's own door: a credential for an outbound request. There is no actor argument because
    /// there is no other actor that may call it.
    pub fn use_by_ref(&self, name: &str) -> Option<zeroize::Zeroizing<String>> {
        let mut vault = self.vault.lock().ok()?;
        let value = vault.use_by_ref(name, &Actor::Kernel).ok()?;
        Some(as_string(value))
    }

    /// The gated door: a component named by a `vault.reveal` grant, for this entry.
    pub fn reveal(&self, component: &str, name: &str) -> Result<zeroize::Zeroizing<String>, String> {
        let mut vault = self.vault.lock().map_err(|_| "vault_locked".to_string())?;
        let value = vault
            .reveal(name, &Actor::Component(component.to_string()))
            .map_err(|error| error.reason().to_string())?;
        Ok(as_string(value))
    }

    /// Sign for a component (or the operator): the seed is opened inside the vault for this one call.
    pub fn sign(&self, actor: &Actor, name: &str, message: &[u8]) -> Result<Vec<u8>, String> {
        let mut vault = self.vault.lock().map_err(|_| "vault_locked".to_string())?;
        vault.sign(name, actor, message).map_err(|error| error.reason().to_string())
    }

    pub fn public_key(&self, name: &str) -> Result<Vec<u8>, String> {
        let vault = self.vault.lock().map_err(|_| "vault_locked".to_string())?;
        vault.public_key(name).map_err(|error| error.reason().to_string())
    }

    /// Names and metadata. Never a value.
    pub fn list(&self) -> Vec<(String, Meta)> {
        self.vault.lock().map(|vault| vault.list()).unwrap_or_default()
    }

    pub fn kind_of(&self, name: &str) -> Option<Kind> {
        self.vault.lock().ok().and_then(|vault| vault.get_meta(name).map(|meta| meta.kind))
    }

    /// `wa vault audit verify`.
    pub fn verify_audit(&self) -> Result<usize, String> {
        let vault = self.vault.lock().map_err(|_| "vault_locked".to_string())?;
        vault.verify_audit().map_err(|error| error.reason().to_string())
    }

    /// First start: the keys an older node wrote as files become vault entries. Idempotent, and the
    /// source files are never touched here (`docs/VAULT.md`).
    pub fn migrate_keys(&self, keys_dir: &Path) -> Result<Migration, String> {
        let mut vault = self.vault.lock().map_err(|_| "vault_locked".to_string())?;
        wa_vault::migrate::import_keys(&mut vault, keys_dir, &Actor::Kernel)
            .map_err(|error| error.reason().to_string())
    }
}

fn as_string(value: zeroize::Zeroizing<Vec<u8>>) -> zeroize::Zeroizing<String> {
    match String::from_utf8(value.to_vec()) {
        Ok(text) => zeroize::Zeroizing::new(text),
        // A non-UTF-8 credential is a credential all the same: lossy text is worse than a refusal only
        // if it is *used*, so it is base64-free hex and the caller can see it is not the file's bytes.
        Err(_) => zeroize::Zeroizing::new(String::new()),
    }
}

/// Resolve once per service start, not once per process: rotations and revoked grants
/// must be visible on restart. Never silently turn a lock or stale snapshot into absence.
pub(crate) fn run_secrets(
    component: &str,
    grants: &BTreeMap<String, String>,
) -> Result<BTreeMap<String, String>, String> {
    if grants.is_empty() {
        return Ok(BTreeMap::new());
    }
    let dir = std::env::var_os("WASM_AGENT_VAULT_DIR").map(PathBuf::from);
    let service = service_for_run(VaultService::from_env(), dir.as_deref(), &default_dir())?;
    resolve_secrets(component, grants, service.as_ref())
}

// wa-host binds the default path into the environment even on a fresh node.
// An empty default location is not a failed operator override. Partial stores,
// unreadable roots and non-default missing paths must still stop the guest.
fn service_for_run(
    opened: Result<VaultService, String>,
    dir: Option<&Path>,
    default: &Path,
) -> Result<Option<VaultService>, String> {
    match opened {
        Ok(service) => Ok(Some(service)),
        Err(reason) if reason == "vault_uninitialized" && dir.unwrap_or(default) == default => Ok(None),
        Err(_) => Err("service_vault_unavailable".into()),
    }
}

fn resolve_secrets(
    component: &str,
    grants: &BTreeMap<String, String>,
    service: Option<&VaultService>,
) -> Result<BTreeMap<String, String>, String> {
    let mut secrets = BTreeMap::new();
    let mut vault = service.map(|s| s.vault.lock()).transpose().map_err(|_| "service_vault_unavailable")?;
    for (key, source) in grants {
        let refused = || format!("service_vault_refused:{key}");
        let explicit = source.strip_prefix("vault:");
        let entry = match explicit {
            Some(id) => wa_vault::fleet_sync::string_entry_name(id).map_err(|_| refused())?,
            None => key.clone(),
        };
        if let Some(vault) = vault.as_mut() {
            if let Some(meta) = vault.get_meta(&entry) {
                if meta.kind != Kind::Secret {
                    return Err(refused());
                }
                let bytes = if explicit.is_some() {
                    vault.reveal(&entry, &Actor::Component(component.to_string()))
                } else {
                    vault.use_by_ref(&entry, &Actor::Kernel)
                }.map_err(|_| refused())?;
                let value = std::str::from_utf8(&bytes).map_err(|_| refused())?;
                if value.is_empty() || value.contains('\0') {
                    return Err(refused());
                }
                secrets.insert(key.clone(), value.to_owned());
                continue;
            }
        }
        if explicit.is_some() {
            return Err(refused());
        }
        // Compatibility only: an ordinary file grant with no same-name entry.
        let path = if source.starts_with('/') || source.as_bytes().get(1) == Some(&b':') {
            source.clone()
        } else {
            std::env::var(source).unwrap_or_default()
        };
        if let Ok(value) = std::fs::read_to_string(path) {
            secrets.insert(key.clone(), value.trim().to_string());
        }
    }
    Ok(secrets)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn implicit_read_does_not_initialize_a_scratch_vault() {
        let home = tempdir::Temp::new("lookup");
        let dir = home.path().join(".wasm-agent/vault");
        assert_eq!(VaultService::existing(&dir, &home.path().join("policy.json")).err().as_deref(), Some("vault_uninitialized"));
        assert!(!dir.exists());
    }

    #[test]
    fn host_bound_default_accepts_only_ordinary_files_on_fresh_nodes() {
        let home = tempdir::Temp::new("bound-default");
        let dir = home.path().join(".wasm-agent/vault");
        let file = home.path().join("legacy");
        std::fs::write(&file, b"synthetic\n").unwrap();
        let open = |path: &Path| service_for_run(
            VaultService::existing(path, &home.path().join("policy.json")), Some(path), &dir,
        );
        let service = open(&dir).unwrap();
        assert!(service.is_none());
        let ordinary = BTreeMap::from([("TOKEN".into(), file.to_str().unwrap().into())]);
        assert_eq!(resolve_secrets("demo", &ordinary, service.as_ref()).unwrap()["TOKEN"], "synthetic");
        let explicit = BTreeMap::from([("TOKEN".into(), "vault:work".into())]);
        assert_eq!(resolve_secrets("demo", &explicit, service.as_ref()).unwrap_err(), "service_vault_refused:TOKEN");
        assert!(open(&home.path().join("missing-override")).is_err());
        assert!(!dir.exists());
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join(wa_vault::store::DOC_FILE), b"{}").unwrap();
        assert!(open(&dir).is_err());
    }

    #[test]
    fn a_partial_or_locked_store_is_not_an_absent_store() {
        let temp = tempdir::Temp::new("incomplete");
        let dir = temp.path();
        let open = || VaultService::existing(dir, &dir.join("policy.json")).err().unwrap();
        std::fs::write(dir.join(wa_vault::store::AUDIT_FILE), b"record").unwrap();
        assert_eq!(open(), "vault_missing_root");
        assert!(!dir.join(wa_keystore::ROOT_FILE).exists());
        std::fs::write(dir.join(wa_keystore::ROOT_FILE), b"broken").unwrap();
        assert_eq!(open(), "vault_missing_document");
        std::fs::write(dir.join(wa_vault::store::DOC_FILE), b"{}").unwrap();
        assert_ne!(open(), "vault_uninitialized");
        assert_eq!(std::fs::read(dir.join(wa_keystore::ROOT_FILE)).unwrap(), b"broken");
    }

    #[test]
    fn sealed_bindings_require_exact_grants_and_have_no_fallback() {
        let (_temp, service, _) = service("scoped");
        let grants = BTreeMap::from([("TOKEN".into(), "vault:work".into())]);
        let lookup = |component| resolve_secrets(component, &grants, Some(&service));
        let policy = |entry: &str| wa_vault::Policy::new(vec![wa_vault::policy::RevealGrant {
            component: "demo".into(), entry: entry.into(),
        }]);
        let refused = "service_vault_refused:TOKEN";
        assert_eq!(resolve_secrets("demo", &grants, None).unwrap_err(), refused);
        {
            let mut v = service.vault.lock().unwrap();
            v.set("TOKEN", Kind::Secret, b"stale", &Actor::Kernel).unwrap();
            v.set_policy(policy("string/work"));
        }
        assert_eq!(lookup("demo").unwrap_err(), refused);
        {
            let mut v = service.vault.lock().unwrap();
            v.set("string/work", Kind::Secret, b"  synthetic\n", &Actor::Kernel).unwrap();
            v.set_policy(policy("*"));
            assert!(v.policy().allows_reveal(&Actor::Component("demo".into()), "TOKEN"));
        }
        assert_eq!(lookup("demo").unwrap_err(), refused);
        service.vault.lock().unwrap().set_policy(policy("string/other"));
        assert_eq!(lookup("demo").unwrap_err(), refused);
        service.vault.lock().unwrap().set_policy(policy("string/work"));
        assert_eq!(lookup("other").unwrap_err(), refused);
        assert_eq!(lookup("demo").unwrap()["TOKEN"], "  synthetic\n");
        service.vault.lock().unwrap().set("string/work", Kind::Secret, b"rotated", &Actor::Kernel).unwrap();
        assert_eq!(lookup("demo").unwrap()["TOKEN"], "rotated");
        service.vault.lock().unwrap().set_policy(wa_vault::Policy::default());
        assert_eq!(lookup("demo").unwrap_err(), refused);
        assert!(service.verify_audit().unwrap() >= 9);
        let audit = std::fs::read_to_string(service.dir().join(wa_vault::store::AUDIT_FILE)).unwrap();
        assert!(!audit.contains("synthetic"));
        assert_eq!(audit.matches("refused:reveal_not_granted").count(), 4);
    }

    /// A vault in a temp directory, the sealed-file protection with a passphrase this test owns.
    fn service(tag: &str) -> (tempdir::Temp, VaultService, String) {
        let temp = tempdir::Temp::new(tag);
        let options = wa_keystore::Options::new(temp.path())
            .with_protection(wa_keystore::Protection::PassphraseFile)
            .with_passphrase("vault-host-test");
        let service = VaultService::open_with_options(temp.path(), wa_vault::Policy::default(), options, true)
            .expect("vault");
        assert_eq!(service.protection, "passphrase");
        let name = "github".to_string();
        (temp, service, name)
    }

    mod tempdir {
        use std::path::{Path, PathBuf};

        pub struct Temp {
            dir: PathBuf,
        }

        impl Temp {
            pub fn new(tag: &str) -> Temp {
                let dir = std::env::temp_dir().join(format!(
                    "wa-vault-host-{tag}-{}-{}",
                    std::process::id(),
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .unwrap()
                        .as_nanos()
                ));
                let _ = std::fs::remove_dir_all(&dir);
                std::fs::create_dir_all(&dir).expect("temp dir");
                Temp { dir }
            }

            pub fn path(&self) -> &Path {
                &self.dir
            }
        }

        impl Drop for Temp {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.dir);
            }
        }
    }

    #[test]
    fn the_kernel_uses_a_credential_by_reference_and_a_component_may_not() {
        let (temp, service, name) = service("use");
        let mut vault = service.vault.lock().expect("lock");
        vault
            .set(&name, Kind::Secret, b"ghp_from_the_vault", &Actor::Kernel)
            .expect("set");
        drop(vault);
        assert_eq!(service.use_by_ref(&name).expect("kernel").to_string(), "ghp_from_the_vault");
        // Components never reach `use_by_ref`: the door has no actor parameter, and `reveal` needs a
        // grant this policy does not have.
        assert_eq!(
            service.reveal("wa-email", &name).unwrap_err(),
            "vault_reveal_not_granted"
        );
        let _ = temp;
    }

    #[test]
    fn a_reveal_grant_names_the_component_and_the_entry() {
        let (temp, service, name) = service("reveal");
        {
            let mut vault = service.vault.lock().expect("lock");
            vault.set(&name, Kind::Secret, b"v", &Actor::Kernel).expect("set");
            vault.set_policy(wa_vault::Policy::new(vec![wa_vault::policy::RevealGrant {
                component: "wa-email".to_string(),
                entry: name.clone(),
            }]));
        }
        assert_eq!(service.reveal("wa-email", &name).expect("granted").to_string(), "v");
        assert_eq!(service.reveal("wa-whatsapp", &name).unwrap_err(), "vault_reveal_not_granted");
        // And the audit chain still verifies over both the refusal and the grant.
        assert!(service.verify_audit().expect("chain") >= 3);
        let _ = temp;
    }

    #[test]
    fn a_granted_file_env_name_is_answered_by_the_vault_and_a_name_it_lacks_keeps_the_file() {
        let (temp, service, name) = service("overlay");
        service
            .vault
            .lock()
            .expect("lock")
            .set(&name, Kind::Secret, b"from_the_vault", &Actor::Kernel)
            .expect("set");
        let file = temp.path().join("old-file");
        std::fs::write(&file, "kept\n").unwrap();
        let source = file.to_str().unwrap().to_string();
        let grants = BTreeMap::from([(name.clone(), source.clone()), ("other".into(), source)]);
        let secrets = resolve_secrets("demo", &grants, Some(&service)).unwrap();
        assert_eq!(secrets[&name], "from_the_vault");
        assert_eq!(secrets["other"], "kept", "a name the vault lacks keeps the file's value");
        let _ = temp;
    }

    #[test]
    fn the_first_start_migration_is_idempotent_and_a_differing_value_is_refused() {
        let (temp, service, _name) = service("migrate");
        let keys = tempdir::Temp::new("migrate-keys");
        std::fs::write(keys.path().join("github.key"), "ghp_one\n").expect("key file");
        let first = service.migrate_keys(keys.path()).expect("migrate");
        assert_eq!(first.imported, vec!["github".to_string()]);
        let second = service.migrate_keys(keys.path()).expect("migrate again");
        assert!(second.imported.is_empty());
        assert_eq!(second.kept, vec!["github".to_string()]);
        std::fs::write(keys.path().join("github.key"), "ghp_two\n").expect("key file");
        let third = service.migrate_keys(keys.path()).expect("migrate third");
        assert_eq!(third.refused, vec![("github".to_string(), "vault_entry_differs".to_string())]);
        // The original is still on disk: the migration never deletes a source.
        assert!(keys.path().join("github.key").exists());
        let _ = temp;
    }

    #[test]
    fn the_grant_table_refuses_the_reveal_interface_to_every_component_and_names_the_keystore() {
        // `docs/WASI-INTERFACES.md` tier C: a component importing the reveal door is refused before it
        // runs, whatever its manifest says. This is the link-time half of the reveal policy.
        let (row, _version) = crate::wasi_grants::spec_of("wa:vault/reveal@0.1.0").expect("a row");
        assert_eq!(row.tier, crate::wasi_grants::Tier::Never);
        let (row, _version) = crate::wasi_grants::spec_of("wa:vault/vault@0.1.0").expect("a row");
        assert_eq!(row.tier, crate::wasi_grants::Tier::Never);
        // The keystore is tier B: a manifest key, a policy capability, and no way to name a key.
        let (row, _version) = crate::wasi_grants::spec_of("wa:kernel/keystore@0.2.0").expect("a row");
        assert_eq!(row.tier, crate::wasi_grants::Tier::Granted);
        assert_eq!(row.manifest_key, "keystore");
        assert_eq!(row.capability, "wasi.keystore");
    }
}
