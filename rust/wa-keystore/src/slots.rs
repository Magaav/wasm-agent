//! Key slots: LUKS-like independent wraps of ONE root key (docs/VAULT.md, "Key slots").
//!
//! The root data key never changes when a slot is added or removed; each slot is one more way to unwrap
//! it. The manifest (`root-key.slots`) is non-secret: slot id, kind, file, created, last used, and the
//! root's fingerprint (`root_id`, a one-way digest, so a slot copied from another vault is refused instead
//! of silently answering a different key).
//!
//! | kind | where the unwrapping key lives | needs a human |
//! | --- | --- | --- |
//! | `keyring` | the kernel user keyring - VOLATILE, lost at every reboot | no |
//! | `tpm2` | `systemd-creds --user --with-key=host+tpm2` | no |
//! | `host` | `systemd-creds --user --with-key=host` (a host without a TPM) | no |
//! | `passphrase` | Argon2id of an operator passphrase | yes |
//! | `recovery` | a 160-bit recovery code printed ONCE | yes |
//! | `dpapi` | Windows DPAPI, user scope | no |
//! | `file` | a random 256-bit key in the same 0600 slot file, ahead of the sealed root - portable to any
//! OS and device (Termux/Android included); the OS account and the file mode are the boundary, so it is the
//! weakest automatic slot and is only enrolled on `wa vault slot add file` | no |
//!
//! Open order: keyring, then the automatic durable slots (`dpapi`, `tpm2`, `host`, `file`), then the human
//! ones (only when a passphrase or a recovery code was supplied). When the keyring slot fails and another
//! slot opens, the keyring slot is re-seeded, so the next process takes the fast path again. Measured on avell (14/12): a keyring-only
//! vault (`root-key.wrap`, 73 bytes, from 17/11) answered `sealed_blob_refused` to everyone after the
//! 06:29 reboot, because the only key that could open it had lived in the wiped keyring.
use std::path::Path;

use ring::rand::SecureRandom;
use zeroize::Zeroizing;

use crate::{creds, seal, Error, Keystore, Options, Protection, Result, KDF_DOMAIN, ROOT_FILE};

/// The slot manifest, next to `root-key.wrap`.
pub const MANIFEST_FILE: &str = "root-key.slots";
const MANIFEST_HEADER: &str = "wa-keystore-slots v1";
/// The associated data of a recovery slot, so a recovery blob can never be read as a passphrase blob.
const RECOVERY_CONTEXT: &[u8] = b"wa-keystore-v1|recovery";
const RECOVERY_CHECK: &[u8] = b"wa-recovery-v1";
const B32: &[u8; 32] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
/// Recovery entropy: 160 bits, 32 base32 characters, plus 4 checksum characters = 36, typed as 9 groups of 4.
const RECOVERY_BYTES: usize = 20;
const RECOVERY_CHARS: usize = 36;
/// `last_used` is rewritten at most this often: a manifest write per `wa vault` command is churn, not record.
const LAST_USED_GRANULARITY: i64 = 3600;
/// A `file` slot: the 256-bit wrapping key ahead of the sealed root in one 0600 file.
const FILE_SLOT_KEY_LEN: usize = 32;
/// The exact size of a `file` slot blob: its key plus one sealed root (`SEALED_ROOT_LEN`).
const FILE_SLOT_LEN: usize = FILE_SLOT_KEY_LEN + crate::SEALED_ROOT_LEN;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SlotKind {
    Keyring,
    Tpm2,
    Host,
    File,
    Passphrase,
    Recovery,
    Dpapi,
}

impl SlotKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            SlotKind::Keyring => "keyring",
            SlotKind::Tpm2 => "tpm2",
            SlotKind::Host => "host",
            SlotKind::File => "file",
            SlotKind::Passphrase => "passphrase",
            SlotKind::Recovery => "recovery",
            SlotKind::Dpapi => "dpapi",
        }
    }

    pub fn parse(name: &str) -> Result<SlotKind> {
        Ok(match name {
            "keyring" => SlotKind::Keyring,
            "tpm2" => SlotKind::Tpm2,
            "host" => SlotKind::Host,
            "file" => SlotKind::File,
            "passphrase" => SlotKind::Passphrase,
            "recovery" => SlotKind::Recovery,
            "dpapi" => SlotKind::Dpapi,
            other => return Err(Error::bad(format!("slot_kind_unknown:{other}"))),
        })
    }

    /// Survives a reboot. The keyring is the one slot that does not.
    pub fn durable(&self) -> bool {
        !matches!(self, SlotKind::Keyring)
    }

    /// Opens with no human.
    pub fn automatic(&self) -> bool {
        matches!(self, SlotKind::Keyring | SlotKind::Tpm2 | SlotKind::Host | SlotKind::File | SlotKind::Dpapi)
    }

    fn order(&self) -> u8 {
        match self {
            SlotKind::Keyring => 0,
            SlotKind::Dpapi => 1,
            SlotKind::Tpm2 => 2,
            SlotKind::Host => 3,
            SlotKind::File => 4,
            SlotKind::Passphrase => 5,
            SlotKind::Recovery => 6,
        }
    }

    fn from_protection(protection: Protection) -> SlotKind {
        match protection {
            Protection::Dpapi => SlotKind::Dpapi,
            Protection::KernelKeyring => SlotKind::Keyring,
            Protection::PassphraseFile => SlotKind::Passphrase,
        }
    }
}

/// One slot as the manifest records it. Nothing here is secret.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Slot {
    pub id: String,
    pub kind: SlotKind,
    pub file: String,
    pub created: i64,
    pub last_used: i64,
}

#[derive(Clone, Debug, Default)]
pub(crate) struct Manifest {
    pub root_id: String,
    pub slots: Vec<Slot>,
    /// `false` for a vault written before slots existed: its one slot is `root-key.wrap` itself, and the
    /// manifest is only written when a slot is added.
    pub persisted: bool,
}

impl Manifest {
    pub(crate) fn read(dir: &Path) -> Result<Option<Manifest>> {
        let path = dir.join(MANIFEST_FILE);
        let text = match std::fs::read_to_string(&path) {
            Ok(text) => text,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(Error::bad(format!("keystore_slots_unreadable: {error}"))),
        };
        let mut lines = text.lines();
        if lines.next().map(str::trim) != Some(MANIFEST_HEADER) {
            return Err(Error::bad("keystore_slots_corrupt:header"));
        }
        let mut manifest = Manifest { persisted: true, ..Manifest::default() };
        for line in lines {
            let fields: Vec<&str> = line.split('\t').collect();
            match fields.as_slice() {
                ["root_id", id] => manifest.root_id = id.to_string(),
                ["slot", id, kind, file, created, last_used] => {
                    if !safe_file(file) {
                        return Err(Error::bad("keystore_slots_corrupt:file"));
                    }
                    manifest.slots.push(Slot {
                        id: id.to_string(),
                        kind: SlotKind::parse(kind)
                            .map_err(|_| Error::bad(format!("keystore_slots_corrupt:kind:{kind}")))?,
                        file: file.to_string(),
                        created: created.parse().unwrap_or(0),
                        last_used: last_used.parse().unwrap_or(0),
                    })
                }
                [""] => {}
                _ => return Err(Error::bad("keystore_slots_corrupt:line")),
            }
        }
        if manifest.slots.is_empty() {
            return Err(Error::bad("keystore_slots_corrupt:empty"));
        }
        Ok(Some(manifest))
    }

    /// A vault from before slots: `root-key.wrap` is its only slot, of the protection its shape says.
    pub(crate) fn legacy(dir: &Path, protection: Protection) -> Manifest {
        let kind = SlotKind::from_protection(protection);
        let created = std::fs::metadata(dir.join(ROOT_FILE))
            .and_then(|meta| meta.modified())
            .ok()
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|elapsed| elapsed.as_secs() as i64)
            .unwrap_or(0);
        Manifest {
            root_id: String::new(),
            slots: vec![Slot { id: kind.as_str().to_string(), kind, file: ROOT_FILE.to_string(), created, last_used: 0 }],
            persisted: false,
        }
    }

    pub(crate) fn write(&mut self, dir: &Path) -> Result<()> {
        let mut text = format!("{MANIFEST_HEADER}\nroot_id\t{}\n", self.root_id);
        for slot in &self.slots {
            text.push_str(&format!(
                "slot\t{}\t{}\t{}\t{}\t{}\n",
                slot.id,
                slot.kind.as_str(),
                slot.file,
                slot.created,
                slot.last_used
            ));
        }
        write_atomic(&dir.join(MANIFEST_FILE), text.as_bytes())?;
        self.persisted = true;
        Ok(())
    }

    pub(crate) fn durable_count(&self) -> usize {
        self.slots.iter().filter(|slot| slot.kind.durable()).count()
    }
}

/// A slot file name is a plain name inside the vault directory, never a path.
fn safe_file(name: &str) -> bool {
    !name.is_empty()
        && name.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        && !name.starts_with('.')
}

/// Write through a temp file and a rename, 0600, so a concurrent reader sees the old bytes or the new ones,
/// never half of either (two processes re-seeding after one reboot is the ordinary case).
pub(crate) fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let parent = path.parent().ok_or_else(|| Error::bad("keystore_dir"))?;
    std::fs::create_dir_all(parent).map_err(|error| Error::bad(format!("keystore_dir: {error}")))?;
    let mut nonce = [0u8; 6];
    let _ = ring::rand::SystemRandom::new().fill(&mut nonce);
    let name = path.file_name().and_then(|name| name.to_str()).unwrap_or("file");
    let temp = parent.join(format!(".{name}.{}.tmp", hex(&nonce)));
    crate::write_0600(&temp, bytes)?;
    std::fs::rename(&temp, path).map_err(|error| {
        let _ = std::fs::remove_file(&temp);
        Error::bad(format!("keystore_write: {error}"))
    })
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs() as i64)
        .unwrap_or(0)
}

/// The root's public fingerprint: 8 bytes of a domain-separated SHA-256. One-way; says which root a slot
/// must answer, never anything about the key.
pub(crate) fn root_id(root: &[u8; 32]) -> String {
    let mut context = ring::digest::Context::new(&ring::digest::SHA256);
    context.update(KDF_DOMAIN);
    context.update(b"|root-id|");
    context.update(root);
    hex(&context.finish().as_ref()[..8])
}

/// A recovery code, shown to the operator once. `Display` is the typed form (`ABCD-EFGH-...`); `Debug` is
/// redacted so a stray `{:?}` cannot log it.
pub struct RecoveryCode(Zeroizing<String>);

impl RecoveryCode {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Display for RecoveryCode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::fmt::Debug for RecoveryCode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("RecoveryCode(<redacted>)")
    }
}

fn recovery_checksum(bytes: &[u8]) -> [u8; 4] {
    let mut context = ring::digest::Context::new(&ring::digest::SHA256);
    context.update(RECOVERY_CHECK);
    context.update(bytes);
    let digest = context.finish();
    let d = digest.as_ref();
    let bits = ((d[0] as u32) << 12) | ((d[1] as u32) << 4) | ((d[2] as u32) >> 4);
    [
        B32[((bits >> 15) & 31) as usize],
        B32[((bits >> 10) & 31) as usize],
        B32[((bits >> 5) & 31) as usize],
        B32[(bits & 31) as usize],
    ]
}

fn base32(bytes: &[u8]) -> Zeroizing<Vec<u8>> {
    let mut out = Zeroizing::new(Vec::with_capacity(bytes.len() * 8 / 5 + 1));
    let mut buffer: u32 = 0;
    let mut bits = 0;
    for byte in bytes {
        buffer = (buffer << 8) | *byte as u32;
        bits += 8;
        while bits >= 5 {
            bits -= 5;
            out.push(B32[((buffer >> bits) & 31) as usize]);
        }
        buffer &= (1 << bits) - 1;
    }
    if bits > 0 {
        out.push(B32[((buffer << (5 - bits)) & 31) as usize]);
    }
    out
}

pub(crate) fn generate_recovery() -> Result<(RecoveryCode, Zeroizing<[u8; RECOVERY_BYTES]>)> {
    let mut bytes = Zeroizing::new([0u8; RECOVERY_BYTES]);
    ring::rand::SystemRandom::new()
        .fill(bytes.as_mut())
        .map_err(|_| Error::bad("keystore_entropy_unavailable"))?;
    let mut chars = base32(bytes.as_ref());
    chars.extend_from_slice(&recovery_checksum(bytes.as_ref()));
    let mut text = Zeroizing::new(String::with_capacity(RECOVERY_CHARS + 8));
    for (index, c) in chars.iter().enumerate() {
        if index > 0 && index % 4 == 0 {
            text.push('-');
        }
        text.push(*c as char);
    }
    Ok((RecoveryCode(text), bytes))
}

/// Read a typed recovery code: case, spaces and dashes do not matter, and the digits people confuse with
/// letters (`0`/`O`, `1`/`I`, `8`/`B`) are read as the letters the alphabet has. A typo is
/// `recovery_code_malformed` (the checksum caught it), never a slow wrong-key refusal.
pub(crate) fn parse_recovery(text: &str) -> Result<Zeroizing<[u8; RECOVERY_BYTES]>> {
    let mut chars = Zeroizing::new(Vec::with_capacity(RECOVERY_CHARS));
    for c in text.chars() {
        if c == '-' || c.is_whitespace() {
            continue;
        }
        let c = match c.to_ascii_uppercase() {
            '0' => 'O',
            '1' => 'I',
            '8' => 'B',
            other => other,
        };
        let value = B32.iter().position(|b| *b as char == c).ok_or_else(|| Error::bad("recovery_code_malformed"))?;
        chars.push(value as u8);
    }
    if chars.len() != RECOVERY_CHARS {
        return Err(Error::bad("recovery_code_malformed"));
    }
    let mut bytes = Zeroizing::new([0u8; RECOVERY_BYTES]);
    let mut buffer: u32 = 0;
    let mut bits = 0;
    let mut index = 0;
    for value in chars.iter().take(32) {
        buffer = (buffer << 5) | *value as u32;
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            bytes[index] = ((buffer >> bits) & 0xff) as u8;
            index += 1;
        }
        buffer &= (1 << bits) - 1;
    }
    let check: Vec<u8> = chars[32..].iter().map(|value| B32[*value as usize]).collect();
    if check != recovery_checksum(bytes.as_ref()) {
        return Err(Error::bad("recovery_code_malformed"));
    }
    Ok(bytes)
}

fn recovery_key(code: &[u8], salt: &[u8]) -> Result<Zeroizing<[u8; 32]>> {
    let prk = ring::hkdf::Salt::new(ring::hkdf::HKDF_SHA256, salt).extract(code);
    let info = [RECOVERY_CONTEXT];
    let okm = prk.expand(&info, crate::SubkeyLen).map_err(|_| Error::bad("keystore_kdf_failed"))?;
    let mut key = Zeroizing::new([0u8; 32]);
    okm.fill(key.as_mut()).map_err(|_| Error::bad("keystore_kdf_failed"))?;
    Ok(key)
}

/// What `add_slot` is asked to enroll. A passphrase arrives here, never on a command line.
pub enum SlotRequest {
    Keyring,
    Tpm2,
    Host,
    File,
    Passphrase(Zeroizing<String>),
    Recovery,
}

impl SlotRequest {
    fn kind(&self) -> SlotKind {
        match self {
            SlotRequest::Keyring => SlotKind::Keyring,
            SlotRequest::Tpm2 => SlotKind::Tpm2,
            SlotRequest::Host => SlotKind::Host,
            SlotRequest::File => SlotKind::File,
            SlotRequest::Passphrase(_) => SlotKind::Passphrase,
            SlotRequest::Recovery => SlotKind::Recovery,
        }
    }
}

/// A slot that was just enrolled, and the recovery code when it was a recovery slot (the only time it
/// exists outside the operator's hands).
#[derive(Debug)]
pub struct Added {
    pub slot: Slot,
    pub recovery_code: Option<RecoveryCode>,
}

/// Non-secret result of checking reboot protection independently of the cache.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Durability {
    Verified(SlotKind),
    Enrolled(SlotKind),
    OwnerRequired,
    Volatile,
    Locked,
}

/// One slot's state as `wa vault status` reports it, without opening the vault.
#[derive(Clone, Debug)]
pub struct SlotState {
    pub slot: Slot,
    /// `usable`, `lost (reboot)`, `refused:<why>`, `automatic`, `needs a human`, `file_missing`.
    pub state: String,
}

/// `wa vault status`, read without unlocking anything and without creating anything.
#[derive(Clone, Debug)]
pub struct Inspection {
    pub root: bool,
    pub protection: Option<Protection>,
    pub slots: Vec<SlotState>,
    /// `present`, `lost`, `refused:<errno>`, or `none` (no keyring slot).
    pub keyring_key: String,
    pub durable: usize,
    pub automatic_durable: usize,
    /// `available`, or `absent:<why>`.
    pub tpm2: String,
}

impl Keystore {
    /// The slots of this vault (empty before a root exists).
    pub fn slots(&self) -> Vec<Slot> {
        self.manifest.as_ref().map(|manifest| manifest.slots.clone()).unwrap_or_default()
    }

    /// Which slot opened the root key in this process (`None` when it was just created).
    pub fn opened_by(&self) -> Option<&str> {
        self.opened_by.as_deref()
    }

    /// Whether this process re-seeded the keyring slot (a reboot, then a durable slot opened).
    pub fn reseeded(&self) -> bool {
        self.reseeded
    }

    fn add_note(&mut self, note: String) {
        self.note = Some(match self.note.take() {
            Some(previous) => format!("{previous}; {note}"),
            None => note,
        });
    }

    /// Try every slot in order; set the root or answer the named reason nothing opened.
    pub(crate) fn open_slots(&mut self, options: &Options, mut manifest: Manifest) -> Result<()> {
        let mut order: Vec<usize> = (0..manifest.slots.len()).collect();
        order.sort_by_key(|index| manifest.slots[*index].kind.order());
        let mut failures: Vec<String> = Vec::new();
        let mut keyring_failed: Option<String> = None;
        let mut human_refusal: Option<Error> = None;
        let mut opened: Option<(usize, Zeroizing<[u8; 32]>)> = None;
        let passphrase = options.passphrase.as_ref().filter(|value| !value.is_empty());
        let recovery = options.recovery_code.as_ref().filter(|value| !value.is_empty());
        for index in order {
            let slot = manifest.slots[index].clone();
            let attempt: std::result::Result<Zeroizing<Vec<u8>>, String> = match slot.kind {
                SlotKind::Passphrase => match passphrase {
                    Some(passphrase) => self.open_passphrase_slot(&slot, passphrase).map_err(|error| {
                        human_refusal.get_or_insert(error.clone());
                        error.reason().to_string()
                    }),
                    None => continue,
                },
                SlotKind::Recovery => match recovery {
                    Some(code) => self.open_recovery_slot(&slot, code).map_err(|error| {
                        human_refusal.get_or_insert(error.clone());
                        error.reason().to_string()
                    }),
                    None => continue,
                },
                _ => self.open_automatic_slot(&slot),
            };
            let reason = match attempt {
                Ok(plain) if plain.len() == 32 => {
                    let mut root = Zeroizing::new([0u8; 32]);
                    root.copy_from_slice(&plain);
                    if manifest.root_id.is_empty() || root_id(&root) == manifest.root_id {
                        opened = Some((index, root));
                        break;
                    }
                    "root_mismatch".to_string()
                }
                Ok(_) => "keystore_root_corrupt".to_string(),
                Err(reason) => reason,
            };
            if slot.kind == SlotKind::Keyring {
                keyring_failed = Some(reason.clone());
            }
            failures.push(format!("{}={}", slot.id, reason));
        }
        let Some((index, root)) = opened else {
            return Err(locked_reason(&manifest, &failures, keyring_failed, human_refusal, passphrase.is_some()));
        };
        self.opened_by = Some(manifest.slots[index].id.clone());
        if manifest.persisted && now() - manifest.slots[index].last_used > LAST_USED_GRANULARITY {
            manifest.slots[index].last_used = now();
            // A read-only vault dir must not make an open fail: last_used is a record, not a lock.
            let _ = manifest.write(&self.dir);
        }
        self.manifest = Some(manifest);
        self.root = Some(root);
        if let Some(reason) = keyring_failed {
            match self.reseed_keyring() {
                Ok(()) => {
                    self.reseeded = true;
                    let by = self.opened_by.clone().unwrap_or_default();
                    self.add_note(format!("keyring_reseeded_from:{by} (the keyring slot was {reason})"));
                }
                Err(error) => self.add_note(format!("keyring_reseed_refused:{}", error.reason())),
            }
        }
        Ok(())
    }

    fn slot_blob(&self, slot: &Slot) -> std::result::Result<Vec<u8>, String> {
        std::fs::read(self.dir.join(&slot.file)).map_err(|error| match error.kind() {
            std::io::ErrorKind::NotFound => "slot_file_missing".to_string(),
            _ => format!("slot_file_unreadable:{}", error.kind()),
        })
    }

    fn open_automatic_slot(&self, slot: &Slot) -> std::result::Result<Zeroizing<Vec<u8>>, String> {
        let blob = self.slot_blob(slot)?;
        match slot.kind {
            SlotKind::Keyring => {
                #[cfg(target_os = "linux")]
                {
                    // READ ONLY: the old path created a fresh wrapping key when the entry was gone, which
                    // after a reboot meant a junk key in the keyring and `sealed_blob_refused` for an
                    // intact file. Absent is now its own word.
                    match crate::keyring::read_existing(&self.dir, self.keyring()) {
                        Ok(Some(key)) => seal::open_with(&key, KDF_DOMAIN, &blob)
                            .map_err(|_| "keyring_key_replaced".to_string()),
                        Ok(None) => Err("keyring_key_lost".to_string()),
                        Err(refusal) => Err(format!("keyring_refused:{}", refusal.name())),
                    }
                }
                #[cfg(not(target_os = "linux"))]
                {
                    let _ = blob;
                    Err("keyring_unavailable".to_string())
                }
            }
            SlotKind::Tpm2 | SlotKind::Host => creds::decrypt(&self.creds_bin, creds::ROOT_NAME, &blob)
                .map_err(|reason| format!("{}_refused:{reason}", slot.kind.as_str())),
            SlotKind::Dpapi => {
                #[cfg(windows)]
                {
                    crate::dpapi::unprotect(KDF_DOMAIN, &blob).map(Zeroizing::new).map_err(|e| e.0)
                }
                #[cfg(not(windows))]
                {
                    Err("dpapi_unavailable".to_string())
                }
            }
            SlotKind::File => {
                if blob.len() != FILE_SLOT_LEN {
                    return Err("slot_file_corrupt".to_string());
                }
                let (key, sealed) = blob.split_at(FILE_SLOT_KEY_LEN);
                let key: &[u8; 32] = key.try_into().map_err(|_| "slot_file_corrupt".to_string())?;
                seal::open_with(key, KDF_DOMAIN, sealed).map_err(|_| "file_slot_refused".to_string())
            }
            SlotKind::Passphrase | SlotKind::Recovery => Err("needs_a_human".to_string()),
        }
    }

    fn open_passphrase_slot(&self, slot: &Slot, passphrase: &str) -> Result<Zeroizing<Vec<u8>>> {
        Self::decrypt_passphrase(&self.slot_blob(slot).map_err(Error::bad)?, passphrase)
    }

    fn decrypt_passphrase(blob: &[u8], passphrase: &str) -> Result<Zeroizing<Vec<u8>>> {
        if blob.len() < 16 + 1 {
            return Err(Error::bad("keystore_root_corrupt"));
        }
        let (salt, sealed) = blob.split_at(16);
        let key = seal::argon2id_key(passphrase.as_bytes(), salt)?;
        seal::open_with(&key, KDF_DOMAIN, sealed).map_err(|error| match error.reason() {
            "sealed_blob_refused" => Error::bad("passphrase_refused"),
            _ => error,
        })
    }

    fn open_recovery_slot(&self, slot: &Slot, code: &str) -> Result<Zeroizing<Vec<u8>>> {
        Self::decrypt_recovery(&self.slot_blob(slot).map_err(Error::bad)?, code)
    }

    fn decrypt_recovery(blob: &[u8], code: &str) -> Result<Zeroizing<Vec<u8>>> {
        let code = parse_recovery(code)?;
        if blob.len() < 16 + 1 {
            return Err(Error::bad("keystore_root_corrupt"));
        }
        let (salt, sealed) = blob.split_at(16);
        let key = recovery_key(code.as_ref(), salt)?;
        seal::open_with(&key, RECOVERY_CONTEXT, sealed).map_err(|error| match error.reason() {
            "sealed_blob_refused" => Error::bad("recovery_code_refused"),
            _ => error,
        })
    }

    /// Seal the open root under a fresh keyring key and rewrite the keyring slot's file, atomically.
    fn reseed_keyring(&mut self) -> Result<()> {
        let file = self
            .manifest
            .as_ref()
            .and_then(|manifest| manifest.slots.iter().find(|slot| slot.kind == SlotKind::Keyring))
            .map(|slot| slot.file.clone())
            .ok_or_else(|| Error::bad("keyring_slot_absent"))?;
        let blob = self.wrap_for(SlotKind::Keyring, None)?;
        write_atomic(&self.dir.join(file), &blob)
    }

    /// One wrap of the open root for `kind`.
    fn wrap_for(&self, kind: SlotKind, secret: Option<&[u8]>) -> Result<Vec<u8>> {
        let root = self.root()?;
        match kind {
            SlotKind::Keyring => {
                #[cfg(target_os = "linux")]
                {
                    let wrapping = crate::keyring::wrapping_key_in(&self.dir, self.keyring()).map_err(Error::from)?;
                    seal::seal_with(&wrapping, KDF_DOMAIN, root.as_ref())
                }
                #[cfg(not(target_os = "linux"))]
                {
                    let _ = root;
                    Err(Error::bad("keystore_protection_unavailable:keyring"))
                }
            }
            SlotKind::Tpm2 | SlotKind::Host => {
                creds::available(&self.creds_bin, kind)
                    .map_err(|reason| Error::bad(format!("slot_unavailable:{}: {reason}", kind.as_str())))?;
                creds::encrypt(&self.creds_bin, kind, creds::ROOT_NAME, root.as_ref())
                    .map_err(|reason| Error::bad(format!("slot_unavailable:{}: {reason}", kind.as_str())))
            }
            SlotKind::File => {
                let mut key = Zeroizing::new([0u8; 32]);
                ring::rand::SystemRandom::new()
                    .fill(key.as_mut())
                    .map_err(|_| Error::bad("keystore_entropy_unavailable"))?;
                let sealed = seal::seal_with(&key, KDF_DOMAIN, root.as_ref())?;
                let mut blob = key.as_ref().to_vec();
                blob.extend_from_slice(&sealed);
                Ok(blob)
            }
            SlotKind::Passphrase | SlotKind::Recovery => {
                let secret = secret.ok_or_else(|| Error::bad("keystore_passphrase_missing"))?;
                let mut salt = [0u8; 16];
                ring::rand::SystemRandom::new()
                    .fill(&mut salt)
                    .map_err(|_| Error::bad("keystore_entropy_unavailable"))?;
                let sealed = if kind == SlotKind::Passphrase {
                    let key = seal::argon2id_key(secret, &salt)?;
                    seal::seal_with(&key, KDF_DOMAIN, root.as_ref())?
                } else {
                    let key = recovery_key(secret, &salt)?;
                    seal::seal_with(&key, RECOVERY_CONTEXT, root.as_ref())?
                };
                let mut blob = salt.to_vec();
                blob.extend_from_slice(&sealed);
                Ok(blob)
            }
            SlotKind::Dpapi => {
                #[cfg(windows)]
                {
                    crate::dpapi::protect(KDF_DOMAIN, root.as_ref())
                }
                #[cfg(not(windows))]
                {
                    Err(Error::bad("keystore_protection_unavailable:dpapi"))
                }
            }
        }
    }

    /// Enroll one more slot over the SAME root. Needs an open keystore: a slot can only wrap a key this
    /// process holds.
    pub fn add_slot(&mut self, request: SlotRequest) -> Result<Added> {
        self.root()?;
        let mut manifest = self.manifest.clone().ok_or_else(|| Error::bad("keystore_root_missing"))?;
        let added = self.stage_slot(&mut manifest, request)?;
        manifest.write(&self.dir)?;
        self.manifest = Some(manifest);
        Ok(added)
    }

    fn stage_slot(&self, manifest: &mut Manifest, request: SlotRequest) -> Result<Added> {
        let kind = request.kind();
        if kind == SlotKind::Keyring && manifest.slots.iter().any(|slot| slot.kind == SlotKind::Keyring) {
            return Err(Error::bad("slot_exists:keyring"));
        }
        let mut recovery_code = None;
        let blob = match &request {
            SlotRequest::Passphrase(passphrase) => {
                if passphrase.is_empty() {
                    return Err(Error::bad("keystore_passphrase_missing"));
                }
                self.wrap_for(kind, Some(passphrase.as_bytes()))?
            }
            SlotRequest::Recovery => {
                let (code, bytes) = generate_recovery()?;
                recovery_code = Some(code);
                self.wrap_for(kind, Some(bytes.as_ref()))?
            }
            _ => self.wrap_for(kind, None)?,
        };
        let id = if kind == SlotKind::Keyring {
            "keyring".to_string()
        } else {
            let mut attempts = 0;
            loop {
                attempts += 1;
                if attempts > 32 {
                    return Err(Error::bad("slot_path_unavailable"));
                }
                let mut tag = [0u8; 2];
                ring::rand::SystemRandom::new()
                    .fill(&mut tag)
                    .map_err(|_| Error::bad("keystore_entropy_unavailable"))?;
                let id = format!("{}-{}", kind.as_str(), hex(&tag));
                let unused = |ext| matches!(
                    self.dir.join(format!("slot-{id}.{ext}")).symlink_metadata(),
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound
                );
                if !manifest.slots.iter().any(|slot| slot.id == id) && unused("wrap") && unused("cred") {
                    break id;
                }
            }
        };
        let root_file_free = !manifest.slots.iter().any(|slot| slot.file == ROOT_FILE)
            && !self.dir.join(ROOT_FILE).exists();
        let file = if kind == SlotKind::Keyring && root_file_free {
            ROOT_FILE.to_string()
        } else if matches!(kind, SlotKind::Tpm2 | SlotKind::Host) {
            format!("slot-{id}.cred")
        } else {
            format!("slot-{id}.wrap")
        };
        write_atomic(&self.dir.join(&file), &blob)?;
        let stamp = now();
        let slot = Slot { id, kind, file, created: stamp, last_used: 0 };
        manifest.slots.push(slot.clone());
        if manifest.root_id.is_empty() {
            manifest.root_id = root_id(self.root()?);
        }
        Ok(Added { slot, recovery_code })
    }

    /// Remove one slot. Refuses the last durable slot (a reboot would lock the vault for good) and the slot
    /// whose file is `root-key.wrap` (older builds read that file directly).
    pub fn remove_slot(&mut self, id: &str) -> Result<Slot> {
        self.root()?;
        let mut manifest = self.manifest.clone().ok_or_else(|| Error::bad("keystore_root_missing"))?;
        let index = manifest
            .slots
            .iter()
            .position(|slot| slot.id == id)
            .ok_or_else(|| Error::bad(format!("slot_unknown:{id}")))?;
        let slot = manifest.slots[index].clone();
        if slot.kind.durable() && manifest.durable_count() <= 1 {
            return Err(Error::bad(format!("slot_remove_refused_last_durable:{id}")));
        }
        if slot.file == ROOT_FILE {
            return Err(Error::bad(format!("slot_remove_refused_primary:{id}")));
        }
        if manifest.slots.len() <= 1 {
            return Err(Error::bad(format!("slot_remove_refused_last_slot:{id}")));
        }
        manifest.slots.remove(index);
        if manifest.root_id.is_empty() {
            manifest.root_id = root_id(self.root()?);
        }
        manifest.write(&self.dir)?;
        let _ = std::fs::remove_file(self.dir.join(&slot.file));
        self.manifest = Some(manifest);
        Ok(slot)
    }

    pub(crate) fn publish_root(&mut self, blob: Option<Vec<u8>>, recovery: bool) -> Result<Option<Added>> {
        let keyring = self.protection == Protection::KernelKeyring;
        let mut manifest = Manifest::legacy(&self.dir, self.protection);
        manifest.slots[0].created = now();
        manifest.root_id = root_id(self.root()?);
        if self.auto_durable {
            match creds::available(&self.creds_bin, SlotKind::Tpm2) {
                Ok(()) => {
                    if let Err(error) = self.stage_slot(&mut manifest, SlotRequest::Tpm2) {
                        self.add_note(format!("tpm2_slot_not_enrolled:{}", error.reason()));
                    }
                }
                Err(reason) => self.add_note(format!("tpm2_slot_not_enrolled:{reason}")),
            }
        }
        if keyring {
            if let Some(passphrase) = self.passphrase.clone().filter(|value| !value.is_empty()) {
                self.stage_slot(&mut manifest, SlotRequest::Passphrase(passphrase))?;
            }
        }
        let added = recovery.then(|| self.stage_slot(&mut manifest, SlotRequest::Recovery)).transpose()?;
        if manifest.durable_count() == 0 {
            return Err(Error::bad("vault_creation_refused_no_durable_slot: run wa vault init and save the recovery code, or configure a passphrase"));
        }
        let blob = match blob {
            Some(blob) => blob,
            None => self.wrap_root(self.root()?, &mut None)?,
        };
        // Commit durable protection first. A missing volatile cache can be re-seeded.
        if !keyring {
            write_atomic(&self.root_path(), &blob)?;
        }
        if keyring || recovery || self.auto_durable {
            manifest.write(&self.dir)?;
        }
        self.manifest = Some(manifest);
        if keyring {
            if let Err(error) = write_atomic(&self.root_path(), &blob) {
                self.add_note(format!("keyring_cache_not_written:{}", error.reason()));
            }
        }
        Ok(added)
    }

    /// Drop this vault's keyring key: `wa vault lock`, and exactly what a reboot does. Refused when no
    /// durable slot exists, because then it would destroy the vault rather than lock it.
    pub fn forget_keyring_key(&self) -> Result<bool> {
        let manifest = self.manifest.as_ref().ok_or_else(|| Error::bad("keystore_root_missing"))?;
        if manifest.durable_count() == 0 {
            return Err(Error::bad("lock_refused_no_durable_slot: this vault has only a keyring slot; dropping it would lose the vault"));
        }
        #[cfg(target_os = "linux")]
        {
            crate::keyring::forget(&self.dir, self.keyring()).map_err(Error::from)
        }
        #[cfg(not(target_os = "linux"))]
        {
            Ok(false)
        }
    }

    fn existing_manifest(options: &Options) -> Result<Option<Manifest>> {
        let dir = &options.dir;
        let root_file = dir.join(ROOT_FILE);
        let manifest = match Manifest::read(dir)? {
            Some(manifest) => Some(manifest),
            None if root_file.exists() => {
                let blob = std::fs::read(&root_file)
                    .map_err(|error| Error::bad(format!("keystore_root_unreadable: {error}")))?;
                Some(Manifest::legacy(dir, Keystore::protection_for_file(options, &blob)?))
            }
            None => None,
        };
        Ok(manifest)
    }

    /// Inspect the durable wraps directly. Unlike open_slots this never refreshes
    /// last_used, reseeds a cache, or mistakes a keyring hit for reboot safety.
    /// The caller owns the vault lease and decides whether the directory is new.
    pub fn ensure_durable(options: &Options, repair: bool) -> Result<Durability> {
        let scratch = options.scratch_default()?;
        let options = scratch.as_ref().unwrap_or(options);
        let Some(mut manifest) = Self::existing_manifest(options)? else {
            return Err(Error::bad("keystore_root_missing"));
        };
        if manifest.persisted && (manifest.root_id.len() != 16 || !manifest.root_id.bytes().all(|b| b.is_ascii_hexdigit())) {
            return Err(Error::bad("keystore_slots_corrupt"));
        }
        let mut store = Self::unopened(options);
        let mut owner = false;
        let mut verified = None;
        let mut files = std::collections::HashSet::new();
        let mut ids = std::collections::HashSet::new();
        for slot in &manifest.slots {
            if !files.insert(&slot.file) || !ids.insert(&slot.id) || !safe_file(&slot.id)
                || (slot.file != ROOT_FILE && !slot.file.starts_with("slot-"))
            {
                return Err(Error::bad("keystore_slots_corrupt"));
            }
            if !slot.kind.durable() {
                continue;
            }
            let plain = match slot.kind {
                SlotKind::Recovery | SlotKind::Passphrase => {
                    let blob = store.slot_blob(slot).map_err(|_| Error::bad("slot_file_missing"))?;
                    if blob.len() != crate::PASSPHRASE_ROOT_LEN || blob[16] != seal::BLOB_VERSION {
                        return Err(Error::bad("keystore_root_corrupt"));
                    }
                    match (slot.kind, &options.passphrase) {
                        (SlotKind::Passphrase, Some(secret)) => Self::decrypt_passphrase(&blob, secret)?,
                        _ => {
                            owner = true;
                            continue;
                        }
                    }
                }
                _ => store.open_automatic_slot(slot).map_err(|_| Error::bad("durable_slot_unavailable"))?,
            };
            let root: &[u8; 32] = plain.as_slice().try_into().map_err(|_| Error::bad("keystore_root_corrupt"))?;
            if manifest.persisted && root_id(root) != manifest.root_id {
                return Err(Error::bad("root_mismatch"));
            }
            if slot.kind.automatic() || verified.is_none() {
                verified = Some(slot.kind);
            }
        }
        if let Some(kind) = verified {
            return Ok(Durability::Verified(kind));
        }
        if owner {
            return Ok(Durability::OwnerRequired);
        }
        // Only an unambiguous, still-readable volatile primary is eligible.
        // No host fallback, recovery code, or change to the old wrapping key.
        if manifest.slots.len() != 1 || manifest.slots[0].file != ROOT_FILE {
            return Err(Error::bad("keystore_slots_corrupt"));
        }
        let Ok(plain) = store.open_automatic_slot(&manifest.slots[0]) else {
            return Ok(Durability::Locked);
        };
        let root: &[u8; 32] = plain.as_slice().try_into().map_err(|_| Error::bad("keystore_root_corrupt"))?;
        if manifest.persisted && manifest.root_id != root_id(root) {
            return Err(Error::bad("root_mismatch"));
        }
        if !repair {
            return Ok(Durability::Volatile);
        }
        store.root = Some(Zeroizing::new(*root));
        let request = if store.auto_durable && creds::available(&store.creds_bin, SlotKind::Tpm2).is_ok() {
            SlotRequest::Tpm2
        } else if let Some(secret) = &options.passphrase {
            SlotRequest::Passphrase(secret.clone())
        } else {
            return Ok(Durability::Volatile);
        };
        let slot = store.stage_slot(&mut manifest, request)?.slot;
        let mut publish = || -> Result<Durability> {
            let back = match (slot.kind, &options.passphrase) {
                (SlotKind::Passphrase, Some(secret)) => store.open_passphrase_slot(&slot, secret)?,
                _ => store.open_automatic_slot(&slot).map_err(|_| Error::bad("durable_slot_unavailable"))?,
            };
            if back.as_slice() != root {
                return Err(Error::bad("root_mismatch"));
            }
            manifest.write(&options.dir)?;
            Ok(Durability::Enrolled(slot.kind))
        };
        let result = publish();
        if result.is_err() {
            let _ = std::fs::remove_file(options.dir.join(&slot.file));
        }
        result
    }

    /// Read a vault's slots and their states without unlocking or creating anything.
    pub fn inspect(options: &Options) -> Result<Inspection> {
        let dir = &options.dir;
        let manifest = Self::existing_manifest(options)?;
        let root_file = dir.join(ROOT_FILE);
        let protection = if root_file.exists() {
            std::fs::read(&root_file).ok().and_then(|blob| Keystore::protection_for_file(options, &blob).ok())
        } else {
            None
        };
        #[cfg(test)]
        let creds_bin = options.test_creds.as_deref().unwrap_or(crate::DEFAULT_CREDS_BIN);
        #[cfg(not(test))]
        let creds_bin = crate::DEFAULT_CREDS_BIN;
        #[cfg(all(test, target_os = "linux"))]
        let ring = options.test_ring.unwrap_or_else(crate::keyring::user_keyring);
        #[cfg(all(not(test), target_os = "linux"))]
        let ring = crate::keyring::user_keyring();
        #[cfg(not(target_os = "linux"))]
        let ring = 0;
        let tpm2 = match creds::available(creds_bin, SlotKind::Tpm2) {
            Ok(()) => "available".to_string(),
            Err(reason) => format!("absent:{reason}"),
        };
        let mut keyring_key = "none".to_string();
        let mut slots = Vec::new();
        let manifest = manifest.unwrap_or_default();
        for slot in &manifest.slots {
            let present = dir.join(&slot.file).exists();
            let state = if !present {
                "file_missing".to_string()
            } else {
                match slot.kind {
                    SlotKind::Keyring => {
                        keyring_key = keyring_state(dir, ring);
                        match keyring_key.as_str() {
                            "present" => "usable".to_string(),
                            "lost" => "lost (the keyring key is gone: a reboot)".to_string(),
                            other => other.to_string(),
                        }
                    }
                    SlotKind::Tpm2 | SlotKind::Host => {
                        if tpm2 == "available" || slot.kind == SlotKind::Host {
                            "automatic".to_string()
                        } else {
                            format!("automatic, but tpm2 is {tpm2}")
                        }
                    }
                    SlotKind::Dpapi | SlotKind::File => "automatic".to_string(),
                    SlotKind::Passphrase | SlotKind::Recovery => "needs a human (wa vault unlock)".to_string(),
                }
            };
            slots.push(SlotState { slot: slot.clone(), state });
        }
        Ok(Inspection {
            root: !manifest.slots.is_empty(),
            protection,
            durable: manifest.durable_count(),
            automatic_durable: manifest.slots.iter().filter(|slot| slot.kind.durable() && slot.kind.automatic()).count(),
            slots,
            keyring_key,
            tpm2,
        })
    }
}

fn keyring_state(dir: &Path, ring: i32) -> String {
    #[cfg(target_os = "linux")]
    {
        match crate::keyring::read_existing(dir, ring) {
            Ok(Some(_)) => "present".to_string(),
            Ok(None) => "lost".to_string(),
            Err(refusal) => format!("refused:{}", refusal.name()),
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = (dir, ring);
        "unavailable".to_string()
    }
}

/// The one named reason a vault that did not open owes its reader. Never a bare `sealed_blob_refused`.
fn locked_reason(
    manifest: &Manifest,
    failures: &[String],
    keyring_failed: Option<String>,
    human_refusal: Option<Error>,
    passphrase_supplied: bool,
) -> Error {
    if let Some(refusal) = human_refusal {
        return refusal;
    }
    let has_automatic_durable = manifest.slots.iter().any(|slot| slot.kind.durable() && slot.kind.automatic());
    let has_human = manifest.slots.iter().any(|slot| !slot.kind.automatic());
    let only_passphrase = manifest.slots.iter().all(|slot| slot.kind == SlotKind::Passphrase);
    if only_passphrase && !passphrase_supplied {
        // The passphrase-file vault this keystore always had: the refusal it always answered.
        return Error::bad("keystore_passphrase_missing");
    }
    let tried = failures.join(", ");
    let lost = keyring_failed.as_deref().map(|r| r == "keyring_key_lost" || r == "keyring_key_replaced").unwrap_or(false);
    if lost && manifest.durable_count() == 0 {
        return Error::bad(
            "vault_keyring_lost_no_durable_slot: the keyring key was lost (reboot) and this vault has no other slot, so its entries cannot be opened; see wa vault reinit --i-understand-the-old-entries-are-lost",
        );
    }
    if lost && !has_automatic_durable && has_human {
        return Error::bad(
            "vault_locked_after_reboot: the keyring slot was lost (reboot) and no automatic slot is enrolled; run wa vault unlock",
        );
    }
    if lost {
        return Error::bad(format!(
            "vault_locked_after_reboot: the keyring slot was lost (reboot) and no automatic slot opened ({tried}); run wa vault unlock"
        ));
    }
    Error::bad(format!("vault_locked: no slot opened ({tried}); run wa vault unlock"))
}

#[cfg(all(
    target_os = "linux",
    any(target_arch = "x86_64", target_arch = "aarch64")
))]
impl Keystore {
    /// Explicit migration only. Never open normally: that could bypass the
    /// human slot or reseed the very key whose provenance we need to prove.
    pub fn migrate_keyring(options: &Options) -> Result<()> {
        crate::keyring::cache::migrate(&crate::keyring::user_keyring(), options)
            .map_err(|r| Error::bad(format!("keyring_migration_refused:{}", r.name())))
    }

    // Run the expensive KDF outside the global lock. Bind the proof to
    // precisely the bytes decrypted, and revalidate them under the lock.
    pub(crate) fn migration_proof(
        &self,
        options: &Options,
    ) -> Result<impl Fn(&[u8; 32]) -> Result<()> + '_> {
        let refused = || Error::bad("durable_root_unverified");
        let manifest = Manifest::read(&self.dir)?.ok_or_else(refused)?;
        let mut slots = manifest
            .slots
            .iter()
            .filter(|s| s.kind == SlotKind::Keyring);
        let ring = slots.next().ok_or_else(refused)?.clone();
        if slots.next().is_some() {
            return Err(refused());
        }
        for slot in &manifest.slots {
            let Ok(blob) = self.slot_blob(slot) else {
                continue;
            };
            let candidate = match slot.kind {
                SlotKind::Passphrase => options
                    .passphrase
                    .as_ref()
                    .filter(|p| !p.is_empty())
                    .and_then(|p| Self::decrypt_passphrase(&blob, p).ok()),
                SlotKind::Recovery => options
                    .recovery_code
                    .as_ref()
                    .and_then(|p| Self::decrypt_recovery(&blob, p).ok()),
                _ => None,
            };
            let Some(root) = candidate else { continue };
            let id = root_id(root.as_slice().try_into().map_err(|_| refused())?);
            if manifest.root_id != id {
                return Err(refused());
            }
            let human = slot.clone();
            return Ok(move |key: &[u8; 32]| {
                let current = Manifest::read(&self.dir)?.ok_or_else(refused)?;
                let same =
                    |s: &Slot, t: &Slot| s.kind == t.kind && s.id == t.id && s.file == t.file;
                if current.root_id != id
                    || current
                        .slots
                        .iter()
                        .filter(|s| s.kind == SlotKind::Keyring)
                        .count()
                        != 1
                    || !current.slots.iter().any(|s| same(s, &ring))
                    || !current.slots.iter().any(|s| same(s, &human))
                    || self.slot_blob(&human).map_err(Error::bad)? != blob
                {
                    return Err(refused());
                }
                let wrapped = self.slot_blob(&ring).map_err(Error::bad)?;
                if seal::open_with(key, KDF_DOMAIN, &wrapped)? != root {
                    return Err(refused());
                }
                Ok(())
            });
        }
        Err(refused())
    }
}
