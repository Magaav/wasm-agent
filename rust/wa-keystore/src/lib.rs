//! `wa:kernel/keystore` — the key that never leaves the kernel process.
//!
//! `docs/VAULT.md` has the design; this is the code. One root data key (32 bytes) is created once per
//! vault directory and stored **wrapped** by the strongest protection this host has:
//!
//! | host | protection | where the wrapping key lives |
//! | --- | --- | --- |
//! | Windows | `dpapi` | `CryptProtectData`, **user** scope: the blob only unwraps as this user on this machine |
//! | Linux | `keyring` | the session/user kernel keyring (`add_key`/`keyctl`), never a file |
//! | either, fallback | `passphrase` | a 0600 file sealed with an XChaCha20-Poly1305 key derived by Argon2id from an operator passphrase |
//!
//! On top of that primary wrap sit **key slots** (`slots.rs`, docs/VAULT.md "Key slots"): more independent
//! wraps of the SAME root key - `tpm2` (through `systemd-creds --user`), `passphrase`, a one-time-printed
//! `recovery` code - so the volatile keyring (wiped at every reboot) is a fast path, never the only one.
//!
//! What a component gets is **not** a key. [`Keystore::seal`] and [`Keystore::open`] take a namespace
//! (the component's own, bound by the host, never a parameter the guest chooses freely) and a context
//! string (the AAD: for the vault an entry's `name|version`), and answer an opaque blob. The per
//! namespace subkey is HKDF-SHA256 of the root key, so two components' blobs are not openable under
//! each other's namespace even if both names are the same. That is the whole point: "the root key
//! never leaves the kernel" is only true if the interface never hands one out, and this one cannot.
//!
//! Failures are named and carry no secret: a wrong passphrase is `passphrase_refused`, a corrupt blob
//! is `sealed_blob_corrupt`, and neither message includes the blob, the context or a length beyond
//! "sealed".
use std::path::{Path, PathBuf};
use ring::rand::SecureRandom;
use zeroize::Zeroizing;

mod seal;
mod creds;
mod slots;

pub use slots::{Durability, Added, Inspection, RecoveryCode, Slot, SlotKind, SlotRequest, SlotState, MANIFEST_FILE};

/// The `systemd-creds` binary the `tpm2`/`host` slots call (from PATH).
const DEFAULT_CREDS_BIN: &str = "systemd-creds";

#[cfg(target_os = "linux")]
mod keyring;
#[cfg(windows)]
mod dpapi;

/// File the wrapped root key lives in, under the keystore directory.
pub const ROOT_FILE: &str = "root-key.wrap";
/// Private passphrase file written by `wa vault ensure` when no automatic durable slot exists.
pub const PASSPHRASE_FILE: &str = "passphrase";
/// Domain string mixed into every subkey derivation, so a key sealed here cannot be confused with a
/// key sealed by a future format under the same root.
const KDF_DOMAIN: &[u8] = b"wa-keystore-v1";

/// The wrapped-root file's size says which protection wrote it. The root is always 32 bytes, so a sealed
/// blob is `version || nonce[24] || ciphertext+tag[48]` (`seal.rs`) = 73 bytes, and the passphrase file
/// is that with its own 16-byte Argon2id salt in front = 89 bytes.
///
/// This is a *reading* rule, not a format change: both protections have written exactly these sizes
/// since the file existed, so a vault written by either one opens under this build. It exists because
/// the protection is otherwise recorded nowhere, and choosing it per process from a mutable machine
/// resource (the kernel keyring) made one process read another process's file with the wrong cipher:
/// measured on wa-desktop (13/11), a keyring-wrapped file read on the passphrase path had its version
/// byte taken from the keyring blob's nonce, and the vault answered `sealed_blob_version_unknown` for a
/// file that was perfectly intact.
const SEALED_ROOT_LEN: usize = 1 + 24 + 32 + 16;
const PASSPHRASE_ROOT_LEN: usize = 16 + SEALED_ROOT_LEN;

/// Which protection wraps the root key. This is **not** a secret and is reported in
/// `wa vault status` and in the audit line of every start.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Protection {
    /// Windows DPAPI, user scope.
    Dpapi,
    /// The Linux kernel keyring.
    KernelKeyring,
    /// A 0600 file sealed with an Argon2id-derived key. The fallback, and the only one that needs an
    /// operator passphrase.
    PassphraseFile,
}

impl Protection {
    pub fn as_str(&self) -> &'static str {
        match self {
            Protection::Dpapi => "dpapi",
            Protection::KernelKeyring => "keyring",
            Protection::PassphraseFile => "passphrase",
        }
    }

    /// Which protection wrote this wrapped-root file, or `None` when this host cannot tell from the
    /// bytes. Linux: the two shapes are exact and distinct (see `SEALED_ROOT_LEN`). Windows: a DPAPI
    /// blob has no fixed shape, and a Windows host has no ambiguity to resolve — its default protection
    /// does not depend on machine state, so the chosen protection stands.
    pub fn from_root_file(blob: &[u8]) -> Option<Protection> {
        #[cfg(target_os = "linux")]
        {
            match blob.len() {
                SEALED_ROOT_LEN => Some(Protection::KernelKeyring),
                PASSPHRASE_ROOT_LEN => Some(Protection::PassphraseFile),
                _ => None,
            }
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = blob;
            None
        }
    }

    /// Parse the operator's `WASM_AGENT_VAULT_KEYSTORE` override. An unknown value is a refusal, not a
    /// silent default: a typo must not quietly downgrade the protection.
    pub fn parse(name: &str) -> Result<Self> {
        match name {
            "dpapi" => Ok(Protection::Dpapi),
            "keyring" => Ok(Protection::KernelKeyring),
            "passphrase" | "file" => Ok(Protection::PassphraseFile),
            other => Err(Error::bad(format!("keystore_protection_unknown:{other}"))),
        }
    }
}

#[derive(Clone)]
pub struct Options {
    /// The keystore directory (the vault's own directory: `<home>/vault`).
    pub dir: PathBuf,
    /// The operator passphrase, when the fallback protection is used. `None` means "not supplied":
    /// the fallback then refuses rather than sealing under an empty key.
    pub passphrase: Option<Zeroizing<String>>,
    /// Force a protection (the tests do; an operator may with `WASM_AGENT_VAULT_KEYSTORE`).
    pub requested: Option<Protection>,
    /// A recovery code typed by the operator (`wa vault unlock --recovery-code`). Never from the
    /// environment: it is the one secret that must only ever come from a person.
    pub recovery_code: Option<Zeroizing<String>>,
    /// Enroll the automatic durable slot (`tpm2`, where this host round-trips one) when a NEW root is created
    /// with no forced protection. On in `from_env` unless `WASM_AGENT_VAULT_AUTO_TPM2=off`; off in `new`.
    pub auto_durable: bool,
    scratch_root: Option<PathBuf>,
    #[cfg(test)]
    test_ring: Option<i32>,
    #[cfg(test)]
    test_creds: Option<String>,
}

/// Redacted: a passphrase or a recovery code must not reach a log through `{:?}`.
impl std::fmt::Debug for Options {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Options")
            .field("dir", &self.dir)
            .field("passphrase", &self.passphrase.as_ref().map(|_| "<redacted>"))
            .field("requested", &self.requested)
            .field("recovery_code", &self.recovery_code.as_ref().map(|_| "<redacted>"))
            .field("auto_durable", &self.auto_durable)
            .finish()
    }
}

impl Options {
    pub fn new(dir: impl Into<PathBuf>) -> Self {
        Options {
            dir: dir.into(),
            passphrase: None,
            requested: None,
            recovery_code: None,
            auto_durable: false,
            scratch_root: None,
            #[cfg(test)]
            test_ring: None,
            #[cfg(test)]
            test_creds: None,
        }
    }

    pub fn with_recovery_code(mut self, code: impl Into<String>) -> Self {
        self.recovery_code = Some(Zeroizing::new(code.into()));
        self
    }

    pub fn with_auto_durable(mut self, on: bool) -> Self {
        self.auto_durable = on;
        self
    }

    pub fn with_passphrase(mut self, passphrase: impl Into<String>) -> Self {
        self.passphrase = Some(Zeroizing::new(passphrase.into()));
        self
    }

    pub fn with_protection(mut self, protection: Protection) -> Self {
        self.requested = Some(protection);
        self
    }

    /// The process environment is read **here** and nowhere else, so a test can build `Options`
    /// directly and never has to mutate the environment of the whole test binary.
    pub fn from_env(dir: impl Into<PathBuf>) -> Self {
        let mut options = Options::new(dir);
        options.auto_durable =
            std::env::var("WASM_AGENT_VAULT_AUTO_TPM2").map(|value| value.trim() != "off").unwrap_or(true);
        if let Ok(name) = std::env::var("WASM_AGENT_VAULT_KEYSTORE") {
            if let Ok(protection) = Protection::parse(name.trim()) {
                options.requested = Some(protection);
            }
        }
        if let Ok(passphrase) = std::env::var("WASM_AGENT_VAULT_PASSPHRASE") {
            if !passphrase.is_empty() {
                options.passphrase = Some(Zeroizing::new(passphrase));
            }
        }
        if options.passphrase.is_none() {
            if let Ok(text) = std::fs::read_to_string(options.dir.join(PASSPHRASE_FILE)) {
                let trimmed = text.trim();
                if !trimmed.is_empty() {
                    options.passphrase = Some(Zeroizing::new(trimmed.to_string()));
                }
            }
        }
        options.scratch_root = std::env::var_os("WA_TEST_VAULT_ROOT").map(PathBuf::from);
        options
    }

    // Decide after all builders. Pin file protection even with a caller-supplied
    // passphrase: otherwise Linux probes and may select the persistent user ring.
    fn scratch_default(&self) -> Result<Option<Self>> {
        let Some(root) = &self.scratch_root else { return Ok(None) };
        if self.requested.is_some() {
            return Ok(None);
        }
        let options = self.clone().with_protection(Protection::PassphraseFile);
        // Resolve after mkdir to prevent redirecting a fixture into a live vault.
        let root = root.canonicalize().map_err(|_| Error::bad("scratch_root_missing"))?;
        let dir = options.dir.canonicalize().map_err(|_| Error::bad("scratch_dir_missing"))?;
        if root.parent().is_none() || dir == root || !dir.starts_with(&root) {
            return Err(Error::bad("outside_scratch_vault_root"));
        }
        if options.passphrase.is_some() {
            return Ok(Some(options));
        }
        let secret = std::fs::read_to_string(root.join(".wa-test-vault-passphrase"))
            .map_err(|_| Error::bad("scratch_passphrase_missing"))?;
        if secret.len() != 64 || !secret.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(Error::bad("scratch_passphrase_invalid"));
        }
        Ok(Some(options.with_passphrase(secret)))
    }
}

/// Is a root key present? Never says what it is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Status {
    pub root: bool,
    pub protection: Protection,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Error(pub String);

impl Error {
    fn bad(what: impl Into<String>) -> Self {
        Error(what.into())
    }

    pub fn reason(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Error {}

type Result<T> = std::result::Result<T, Error>;

/// The keyless interface the vault engine (and, through the host, a component) talks to.
///
/// The namespace is part of the object, not of the call, so an implementation a component reaches can
/// only ever seal and open its own blobs: there is no argument that widens it.
pub trait Sealer: Send + Sync {
    fn seal(&self, context: &str, plaintext: &[u8]) -> Result<Vec<u8>>;
    fn open(&self, context: &str, sealed: &[u8]) -> Result<Zeroizing<Vec<u8>>>;
}

pub struct Keystore {
    dir: PathBuf,
    protection: Protection,
    passphrase: Option<Zeroizing<String>>,
    /// The root key, unwrapped for the life of this object. Never written, never returned.
    root: Option<Zeroizing<[u8; 32]>>,
    /// Test-only: the keyring this keystore talks to. `Some` in this crate's tests, which point it at a
    /// private keyring they invalidate to get a REAL refusal from the kernel without spending the
    /// machine's key budget; `None` (and absent from every shipping build) means the user's keyring.
    #[cfg(test)]
    ring: Option<i32>,
    /// The one named note this keystore owes an operator, if any: `keystore_keyring_refused:<errno>`
    /// when a refused keyring made it take the passphrase file, `keystore_protection_from_file:<p>` when
    /// the file on disk decided the protection instead of the environment. Printed once by the caller
    /// (`wa vault ...`), never stored and never repeated: a note is a fact about one process's start.
    note: Option<String>,
    /// The slots over this root (`root-key.slots`, or the one legacy `root-key.wrap` slot).
    manifest: Option<slots::Manifest>,
    opened_by: Option<String>,
    reseeded: bool,
    auto_durable: bool,
    creds_bin: String,
}

impl Keystore {
    fn unopened(options: &Options) -> Self {
        Keystore {
            dir: options.dir.clone(),
            protection: options.requested.unwrap_or(Protection::PassphraseFile),
            passphrase: options.passphrase.clone(),
            root: None,
            #[cfg(test)]
            ring: options.test_ring,
            note: None,
            manifest: None,
            opened_by: None,
            reseeded: false,
            auto_durable: options.auto_durable && options.requested.is_none(),
            #[cfg(test)]
            creds_bin: options.test_creds.clone().unwrap_or_else(|| DEFAULT_CREDS_BIN.to_string()),
            #[cfg(not(test))]
            creds_bin: DEFAULT_CREDS_BIN.to_string(),
        }
    }

    /// Open (or prepare) the keystore. Does not create a root key; [`Keystore::ensure_root`] does.
    pub fn open(options: &Options) -> Result<Self> {
        std::fs::create_dir_all(&options.dir)
            .map_err(|error| Error::bad(format!("keystore_dir: {error}")))?;
        let scratch = options.scratch_default()?;
        let options = scratch.as_ref().unwrap_or(options);
        let mut keystore = Self::unopened(options);
        if let Some(manifest) = slots::Manifest::read(&options.dir)? {
            if let Ok(blob) = std::fs::read(keystore.root_path()) {
                if let Ok(on_disk) = Self::protection_for_file(options, &blob) {
                    keystore.protection = on_disk;
                }
            }
            keystore.open_slots(options, manifest)?;
        } else if keystore.root_path().exists() {
            // The FILE says how it was wrapped, and that is the whole rule. Asking the machine instead
            // is what made one process read another process's file with the wrong cipher
            // (`sealed_blob_version_unknown` on an intact file), and it is also what spent the uid's
            // keyring quota on every single `wa vault` command, existing vault or not.
            let blob = std::fs::read(keystore.root_path())
                .map_err(|error| Error::bad(format!("keystore_root_unreadable: {error}")))?;
            let on_disk = Self::protection_for_file(options, &blob)?;
            if let Some(requested) = options.requested {
                if requested != on_disk {
                    keystore.note = Some(format!(
                        "keystore_protection_from_file:{}, so WASM_AGENT_VAULT_KEYSTORE={} is ignored",
                        on_disk.as_str(),
                        requested.as_str()
                    ));
                }
            }
            keystore.protection = on_disk;
            let manifest = slots::Manifest::legacy(&options.dir, on_disk);
            keystore.open_slots(options, manifest)?;
        } else {
            let (protection, note) = resolve_protection(options);
            keystore.protection = protection;
            keystore.note = note;
        }
        Ok(keystore)
    }

    /// How a wrapped-root file that already exists must be read. Linux: by its shape, and an unexpected
    /// length is a refusal rather than a guess (a blob written by a protection this machine does not have
    /// is exactly what guessing used to mis-parse). Elsewhere: the requested protection, else the host
    /// default, as before.
    fn protection_for_file(options: &Options, blob: &[u8]) -> Result<Protection> {
        #[cfg(target_os = "linux")]
        {
            let _ = options;
            Protection::from_root_file(blob).ok_or_else(|| Error::bad("keystore_root_corrupt"))
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = blob;
            Ok(options.requested.unwrap_or_else(|| default_protection(&options.dir)))
        }
    }

    /// The one note this keystore owes an operator (`keystore_keyring_refused:edquot`, …), for the
    /// caller to print once. `None` when the protection it took is the one it asked for.
    pub fn note(&self) -> Option<&str> {
        self.note.as_deref()
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn protection(&self) -> Protection {
        self.protection
    }

    pub fn status(&self) -> Status {
        Status { root: self.root_path().exists(), protection: self.protection }
    }

    /// The keyring this keystore reads its wrapping key from: the user's, except in this crate's tests.
    #[cfg(target_os = "linux")]
    fn keyring(&self) -> i32 {
        #[cfg(test)]
        {
            if let Some(ring) = self.ring {
                return ring;
            }
        }
        keyring::user_keyring()
    }

    /// Test-only: open (and slot) through `ring` and `creds` instead of the user's keyring and PATH.
    #[cfg(test)]
    fn options_for_test(options: Options, ring: Option<i32>, creds: Option<&str>) -> Options {
        Options { test_ring: ring, test_creds: creds.map(str::to_string), ..options }
    }

    /// Test-only: read the wrapping key from `ring` instead of the user's keyring.
    #[cfg(test)]
    fn with_ring(mut self, ring: i32) -> Self {
        self.ring = Some(ring);
        self
    }

    fn root_path(&self) -> PathBuf {
        self.dir.join(ROOT_FILE)
    }

    /// Create the root key if it is absent. Idempotent: an existing root is never replaced, because
    /// replacing it would make every ciphertext already on disk unreadable, silently.
    pub fn ensure_root(&mut self) -> Result<Status> {
        if self.root.is_some() {
            return Ok(self.status());
        }
        self.create_root(false)?;
        Ok(self.status())
    }

    /// Create a fresh root with recovery enrolled before publishing a volatile primary.
    pub fn create_with_recovery(&mut self) -> Result<Added> {
        self.create_root(true)?.ok_or_else(|| Error::bad("keystore_recovery_missing"))
    }

    fn create_root(&mut self, recovery: bool) -> Result<Option<Added>> {
        if self.root.is_some() {
            return Err(Error::bad("vault_exists"));
        }
        let root = generate_root()?;
        let mut note = None;
        // Without a fallback there is no reason to charge the uid's key quota
        // before checking that a durable slot can be enrolled.
        let defer = self.protection == Protection::KernelKeyring && self.passphrase.is_none();
        let blob = if defer { None } else { Some(self.wrap_root(&root, &mut note)?) };
        if note.is_some() {
            // The wrap fell back to the passphrase file, so what this keystore reports from here on —
            // `status().protection`, the audit line, the next `wa vault status` of a new process that
            // reads the file's shape — has to be what the file actually is.
            self.protection = Protection::PassphraseFile;
            self.note = note;
        }
        self.root = Some(root);
        let result = self.publish_root(blob, recovery);
        if result.is_err() {
            self.root = None;
            self.manifest = None;
        }
        result
    }

    /// The root key, for a caller that has to derive something of its own (the kernel's `kv` sealing,
    /// the node identity export). Deliberately crate-visible only: outside this crate there is no way
    /// to obtain a key, only [`Sealer`].
    pub(crate) fn root(&self) -> Result<&Zeroizing<[u8; 32]>> {
        self.root.as_ref().ok_or_else(|| Error::bad("keystore_root_missing"))
    }

    fn wrap_root(&self, root: &[u8; 32], note: &mut Option<String>) -> Result<Vec<u8>> {
        match self.protection {
            Protection::Dpapi => {
                #[cfg(windows)]
                {
                    dpapi::protect(KDF_DOMAIN, root)
                }
                #[cfg(not(windows))]
                {
                    Err(Error::bad("keystore_protection_unavailable:dpapi"))
                }
            }
            Protection::KernelKeyring => {
                #[cfg(target_os = "linux")]
                {
                    // The keyring holds the wrapping key; the file holds the XChaCha blob, so the
                    // root key is never in a file in the clear and never fully in the keyring.
                    match keyring::wrapping_key_in(&self.dir, self.keyring()) {
                        Ok(wrapping) => seal::seal_with(&wrapping, KDF_DOMAIN, root),
                        // A real refusal is not a dead end when a passphrase is configured: the sealed
                        // file is the fallback this keystore exists to take, and it takes it with ONE
                        // named note instead of the hard `keystore_keyring_unavailable` that three
                        // vault rows died with inside the fast path (13/11, the uid's key quota spent).
                        // With no passphrase the answer is exactly what it was: the refusal.
                        Err(refusal) if self.passphrase.is_some() => {
                            *note = Some(format!(
                                "keystore_keyring_refused:{}, using the passphrase file",
                                refusal.name()
                            ));
                            self.passphrase_wrap(root)
                        }
                        Err(refusal) => Err(refusal.into()),
                    }
                }
                #[cfg(not(target_os = "linux"))]
                {
                    let _ = note;
                    Err(Error::bad("keystore_protection_unavailable:keyring"))
                }
            }
            Protection::PassphraseFile => self.passphrase_wrap(root),
        }
    }

    /// The sealed-file half of a wrap: a fresh salt per wrapping, stored in front of the blob so one
    /// passphrase on two machines does not derive one key.
    fn passphrase_wrap(&self, root: &[u8; 32]) -> Result<Vec<u8>> {
        let mut salt = [0u8; 16];
        ring::rand::SystemRandom::new()
            .fill(&mut salt)
            .map_err(|_| Error::bad("keystore_entropy_unavailable"))?;
        let wrapping = self.passphrase_key(&salt)?;
        let sealed = seal::seal_with(&wrapping, KDF_DOMAIN, root)?;
        let mut blob = Vec::with_capacity(salt.len() + sealed.len());
        blob.extend_from_slice(&salt);
        blob.extend_from_slice(&sealed);
        Ok(blob)
    }

    fn passphrase_key(&self, salt: &[u8]) -> Result<Zeroizing<[u8; 32]>> {
        let passphrase = self
            .passphrase
            .as_ref()
            .filter(|value| !value.is_empty())
            .ok_or_else(|| Error::bad("keystore_passphrase_missing"))?;
        seal::argon2id_key(passphrase.as_bytes(), salt)
    }

    /// The `Sealer` for one namespace: seals and opens blobs under this keystore's root key, derived
    /// for `namespace` only. It owns an `Arc` of the keystore, so a host can hand it to a component for
    /// the life of that component while the keystore itself outlives the call.
    pub fn for_namespace(self: &std::sync::Arc<Self>, namespace: &str) -> crate::NamespacedSealer {
        crate::NamespacedSealer { keystore: std::sync::Arc::clone(self), namespace: namespace.to_string() }
    }

    /// The per-namespace subkey. Never returned outside this crate; `NamespacedSealer` uses it and
    /// drops it before the call returns to a guest.
    fn subkey(&self, namespace: &str) -> Result<Zeroizing<[u8; 32]>> {
        let root = self.root()?;
        let salt = ring::hkdf::Salt::new(ring::hkdf::HKDF_SHA256, KDF_DOMAIN);
        // `extract` looks infallible in `ring`'s API for a fixed-length PRK input (`Salt::extract`
        // cannot fail for SHA-256 with any input length), so the key is derived without an error path.
        let prk = salt.extract(root.as_ref());
        let info = [namespace.as_bytes()];
        let okm = prk.expand(&info, SubkeyLen).map_err(|_| Error::bad("keystore_kdf_failed"))?;
        let mut key = Zeroizing::new([0u8; 32]);
        okm.fill(key.as_mut()).map_err(|_| Error::bad("keystore_kdf_failed"))?;
        Ok(key)
    }
}

/// `ring::hkdf::KeyType` for a fixed 32-byte output. A named type because `expand` is generic over it.
struct SubkeyLen;

impl ring::hkdf::KeyType for SubkeyLen {
    fn len(&self) -> usize {
        32
    }
}

/// The `Sealer` a host binds to one namespace before it hands it to a component.
pub struct NamespacedSealer {
    keystore: std::sync::Arc<Keystore>,
    namespace: String,
}

impl Sealer for NamespacedSealer {
    fn seal(&self, context: &str, plaintext: &[u8]) -> Result<Vec<u8>> {
        let key = self.keystore.subkey(&self.namespace)?;
        seal::seal_with(&key, context.as_bytes(), plaintext)
    }

    fn open(&self, context: &str, sealed: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
        let key = self.keystore.subkey(&self.namespace)?;
        seal::open_with(&key, context.as_bytes(), sealed)
    }
}

fn generate_root() -> Result<Zeroizing<[u8; 32]>> {
    let rng = ring::rand::SystemRandom::new();
    let mut root = Zeroizing::new([0u8; 32]);
    rng.fill(root.as_mut()).map_err(|_| Error::bad("keystore_entropy_unavailable"))?;
    Ok(root)
}

/// The host's default protection, for a host that cannot tell a wrapped-root file's shape (Windows).
#[cfg(not(target_os = "linux"))]
fn default_protection(dir: &Path) -> Protection {
    #[cfg(windows)]
    {
        let _ = dir;
        Protection::Dpapi
    }
    #[cfg(not(windows))]
    {
        // No keyring on this host: the passphrase file is the honest fallback, and `wa vault status`
        // says so.
        let _ = dir;
        Protection::PassphraseFile
    }
}

/// The protection a keystore takes when it has no root key yet (so nothing on disk decides it), and the
/// one note that decision owes an operator.
///
/// A real keyring refusal with a passphrase configured is a downgrade we can take and must name: the
/// sealed file is the protection the vault was designed to fall back to, and the alternative is the hard
/// `keystore_keyring_unavailable` that three vault rows died with inside the fast path (13/11 — the uid's
/// 200-key quota spent by the very rows that ran before them). With no passphrase the answer is exactly
/// what it was before this note existed: the passphrase path, and the `keystore_passphrase_missing`
/// refusal that names what is absent. Never weaker, only louder.
fn resolve_protection(options: &Options) -> (Protection, Option<String>) {
    // A forced choice never depends on availability. Don't allocate even a temporary
    // user-ring probe for a sealed-file fixture (or a forced private-ring test).
    if let Some(requested) = options.requested {
        return (requested, None);
    }
    #[cfg(all(test, target_os = "linux"))]
    if let Some(ring) = options.test_ring {
        let available = keyring::available_in(&options.dir, ring).map_err(|error| error.name());
        return resolve_protection_with(options, available);
    }
    #[cfg(windows)]
    {
        resolve_protection_with(options, Ok(()))
    }
    #[cfg(not(windows))]
    {
        resolve_protection_with(options, keyring_availability(&options.dir))
    }
}

/// The decision itself, with the keyring's answer as an argument: that is what makes a refusal — EPERM in
/// a container, EDQUOT when the uid's key budget is spent — testable without spending a real one.
fn resolve_protection_with(
    options: &Options,
    keyring: std::result::Result<(), &'static str>,
) -> (Protection, Option<String>) {
    if let Some(requested) = options.requested {
        return (requested, None);
    }
    #[cfg(windows)]
    {
        let _ = keyring;
        (Protection::Dpapi, None)
    }
    #[cfg(not(windows))]
    {
        let passphrase = options.passphrase.as_ref().map(|value| !value.is_empty()).unwrap_or(false);
        match keyring {
            Ok(()) => (Protection::KernelKeyring, None),
            Err(reason) if passphrase => (
                Protection::PassphraseFile,
                Some(format!("keystore_keyring_refused:{reason}, using the passphrase file")),
            ),
            Err(_) => (Protection::PassphraseFile, None),
        }
    }
}

#[cfg(not(windows))]
fn keyring_availability(dir: &Path) -> std::result::Result<(), &'static str> {
    #[cfg(all(target_os = "linux", any(target_arch = "x86_64", target_arch = "aarch64")))]
    {
        keyring::available(dir).map_err(|refusal| refusal.name())
    }
    #[cfg(not(all(target_os = "linux", any(target_arch = "x86_64", target_arch = "aarch64"))))]
    {
        let _ = dir;
        Err("unsupported")
    }
}

/// Refusals from the kernel keyring reach an operator in the words they have always seen, and reach this
/// crate's caller as a value first ([`keyring::Refusal`]) so the keystore can decide to fall back.
#[cfg(target_os = "linux")]
impl From<keyring::Refusal> for Error {
    fn from(refusal: keyring::Refusal) -> Error {
        match refusal.name() {
            // This build has no syscall numbers for this architecture, so there is no keyring here at
            // all: the refusal names the protection, not the keyring.
            "unsupported" => Error::bad("keystore_protection_unavailable:keyring"),
            _ => Error::bad("keystore_keyring_unavailable"),
        }
    }
}

/// 0600 where the host has POSIX modes; on Windows the file inherits the user's profile ACL, which is
/// the same boundary DPAPI already relies on (docs/VAULT.md says so plainly rather than implying more).
fn write_0600(path: &Path, bytes: &[u8]) -> Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|error| Error::bad(format!("keystore_dir: {error}")))?;
    }
    std::fs::write(path, bytes).map_err(|error| Error::bad(format!("keystore_write: {error}")))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::Permissions::from_mode(0o600);
        std::fs::set_permissions(path, mode)
            .map_err(|error| Error::bad(format!("keystore_chmod: {error}")))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests;
#[cfg(test)]
mod slot_tests;
