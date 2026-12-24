//! Key slots (docs/VAULT.md "Key slots"): what has to be true so that a reboot cannot lock the vault for
//! good. Each temp vault uses one random, expiring fixture entry in @u.
//!
//! The tpm2 rows run where `systemd-creds --user --with-key=host+tpm2` round-trips (avell, 14/12) and print
//! `SKIP tpm2_absent:<why>` and return where it does not (a peer VM with no TPM) - the 77 pattern of a
//! Rust test, named so a skip is never mistaken for a pass.
use super::*;
use std::path::PathBuf;

const NO_CREDS: &str = "/nonexistent/wa-test-systemd-creds";

fn temp(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "wa-keystore-slots-{name}-{}-{:?}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("temp dir");
    dir
}

fn opts(dir: &Path, ring: i32, creds: &str) -> Options {
    Keystore::options_for_test(Options::new(dir).with_auto_durable(true), Some(ring), Some(creds))
}

fn open(options: &Options) -> Result<std::sync::Arc<Keystore>> {
    let mut keystore = Keystore::open(options)?;
    keystore.ensure_root()?;
    Ok(std::sync::Arc::new(keystore))
}

fn tpm2_or_skip(test: &str) -> bool {
    match creds::available(DEFAULT_CREDS_BIN, SlotKind::Tpm2) {
        Ok(()) => true,
        Err(reason) => {
            eprintln!("SKIP {test}: tpm2_absent:{reason}");
            false
        }
    }
}

fn all_files(dir: &Path) -> Vec<u8> {
    let mut bytes = Vec::new();
    for entry in std::fs::read_dir(dir).expect("dir").flatten() {
        bytes.extend(std::fs::read(entry.path()).unwrap_or_default());
    }
    bytes
}

#[test]
fn a_recovery_code_is_grouped_base32_with_a_checksum_and_reads_back_forgivingly() {
    let (code, bytes) = slots::generate_recovery().expect("code");
    let text = code.as_str().to_string();
    assert_eq!(text.len(), 36 + 8, "9 groups of 4 with 8 dashes: {}", text.len());
    assert!(text.split('-').all(|group| group.len() == 4));
    assert_eq!(slots::parse_recovery(&text).expect("parse").as_ref(), bytes.as_ref());
    // Lowercase, spaces instead of dashes, and the look-alike digits a person types.
    let typed = text.to_lowercase().replace('-', " ").replace('o', "0").replace('i', "1");
    assert_eq!(slots::parse_recovery(&typed).expect("forgiving parse").as_ref(), bytes.as_ref());
    // One wrong character is caught by the checksum, by name.
    let mut chars: Vec<char> = text.chars().collect();
    chars[0] = if chars[0] == 'A' { 'B' } else { 'A' };
    let typo: String = chars.into_iter().collect();
    assert_eq!(slots::parse_recovery(&typo).unwrap_err().reason(), "recovery_code_malformed");
    assert_eq!(slots::parse_recovery("short").unwrap_err().reason(), "recovery_code_malformed");
    assert_eq!(format!("{code:?}"), "RecoveryCode(<redacted>)");
}

/// The measured failure (avell, 14/12), with a passphrase slot: the reboot drops the keyring key, the
/// passphrase opens, the keyring slot is re-seeded, and the next open takes the fast path again.
#[test]
fn after_a_reboot_the_passphrase_slot_opens_and_reseeds_the_keyring() {
    let dir = temp("reboot-passphrase");
    let _fixture = keyring::fixture::Fixture::new();
    let ring = keyring::user_keyring();
    let first = open(&opts(&dir, ring, NO_CREDS).with_passphrase("right horse")).expect("create");
    let kinds: Vec<&str> = first.slots().iter().map(|slot| slot.kind.as_str()).collect();
    assert_eq!(kinds, ["keyring", "passphrase"]);
    assert!(first.note().unwrap_or("").contains("tpm2_slot_not_enrolled:systemd_creds_absent"), "{:?}", first.note());
    let sealed = first.for_namespace("vault").seal("k|1", b"value").expect("seal");
    drop(first);

    assert!(keyring::forget(&dir, ring).unwrap(), "the simulated reboot dropped a key that existed");

    let locked = open(&opts(&dir, ring, NO_CREDS)).err().expect("no automatic slot: locked");
    assert!(
        locked.reason().starts_with("vault_locked_after_reboot:") && locked.reason().contains("wa vault unlock"),
        "{}",
        locked.reason()
    );
    assert!(!locked.reason().contains("sealed_blob_refused"));
    let wrong = open(&opts(&dir, ring, NO_CREDS).with_passphrase("wrong horse")).err().expect("wrong");
    assert_eq!(wrong.reason(), "passphrase_refused");

    let unlocked = open(&opts(&dir, ring, NO_CREDS).with_passphrase("right horse")).expect("unlock");
    assert!(unlocked.reseeded());
    assert!(unlocked.opened_by().unwrap().starts_with("passphrase-"));
    assert!(unlocked.note().unwrap().contains("keyring_reseeded_from:passphrase-"), "{:?}", unlocked.note());
    assert_eq!(unlocked.for_namespace("vault").open("k|1", &sealed).expect("same root").as_slice(), b"value");
    drop(unlocked);

    let fast = open(&opts(&dir, ring, NO_CREDS)).expect("the keyring opens again");
    assert_eq!(fast.opened_by(), Some("keyring"));
    assert!(!fast.reseeded());
    assert_eq!(fast.for_namespace("vault").open("k|1", &sealed).expect("same root").as_slice(), b"value");
}

#[test]
fn after_a_reboot_the_tpm2_slot_opens_with_no_human_and_reseeds_the_keyring() {
    if !tpm2_or_skip("tpm2_reboot") {
        return;
    }
    let dir = temp("reboot-tpm2");
    let _fixture = keyring::fixture::Fixture::new();
    let ring = keyring::user_keyring();
    let first = open(&opts(&dir, ring, DEFAULT_CREDS_BIN)).expect("create");
    let kinds: Vec<&str> = first.slots().iter().map(|slot| slot.kind.as_str()).collect();
    assert_eq!(kinds, ["keyring", "tpm2"], "a new vault enrolls tpm2 where the host has one");
    let sealed = first.for_namespace("vault").seal("k|1", b"value").expect("seal");
    drop(first);

    assert!(keyring::forget(&dir, ring).unwrap());
    let inspected = Keystore::inspect(&opts(&dir, ring, DEFAULT_CREDS_BIN)).expect("inspect");
    assert_eq!(inspected.keyring_key, "lost");
    assert_eq!(inspected.tpm2, "available");
    assert_eq!(Keystore::ensure_durable(&opts(&dir, ring, DEFAULT_CREDS_BIN), true).unwrap(), Durability::Verified(SlotKind::Tpm2));
    assert!(keyring::read_existing(&dir, ring).unwrap().is_none(), "ensure never reseeds the keyring");

    let rebooted = open(&opts(&dir, ring, DEFAULT_CREDS_BIN)).expect("tpm2 opens alone");
    assert!(rebooted.opened_by().unwrap().starts_with("tpm2-"));
    assert!(rebooted.reseeded());
    assert_eq!(rebooted.for_namespace("vault").open("k|1", &sealed).expect("same root").as_slice(), b"value");
    drop(rebooted);
    let fast = open(&opts(&dir, ring, DEFAULT_CREDS_BIN)).expect("fast path");
    assert_eq!(fast.opened_by(), Some("keyring"));
}

#[test]
fn a_recovery_code_opens_after_a_reboot_and_a_wrong_one_is_refused_by_name() {
    let dir = temp("recovery");
    let _fixture = keyring::fixture::Fixture::new();
    let ring = keyring::user_keyring();
    let mut keystore = Keystore::open(&opts(&dir, ring, NO_CREDS)).expect("open");
    let added = keystore.create_with_recovery().expect("recovery slot");
    let code = added.recovery_code.expect("the code, once").as_str().to_string();
    assert!(added.slot.id.starts_with("recovery-"));
    let keystore = std::sync::Arc::new(keystore);
    let sealed = keystore.for_namespace("vault").seal("k|1", b"value").expect("seal");
    drop(keystore);
    // The code is nowhere on disk, in any form a grep would find.
    let disk = all_files(&dir);
    assert!(!disk.windows(code.len()).any(|window| window == code.as_bytes()));
    let bare = code.replace('-', "");
    assert!(!disk.windows(bare.len()).any(|window| window == bare.as_bytes()));

    assert!(keyring::forget(&dir, ring).unwrap());
    let (other, _) = slots::generate_recovery().expect("another valid code");
    let wrong = open(&opts(&dir, ring, NO_CREDS).with_recovery_code(other.as_str())).err().expect("wrong");
    assert_eq!(wrong.reason(), "recovery_code_refused");
    let typo = open(&opts(&dir, ring, NO_CREDS).with_recovery_code("AAAA-BBBB")).err().expect("typo");
    assert_eq!(typo.reason(), "recovery_code_malformed");

    let recovered = open(&opts(&dir, ring, NO_CREDS).with_recovery_code(&code)).expect("recovered");
    assert!(recovered.reseeded());
    assert_eq!(recovered.for_namespace("vault").open("k|1", &sealed).expect("same root").as_slice(), b"value");
    for text in [recovered.note().unwrap_or(""), wrong.reason(), typo.reason()] {
        assert!(!text.contains(&code) && !text.contains(&bare), "a code reached a message");
    }
}

#[test]
fn the_last_durable_slot_and_the_primary_cannot_be_removed() {
    let dir = temp("remove");
    let _fixture = keyring::fixture::Fixture::new();
    let ring = keyring::user_keyring();
    let mut keystore = Keystore::open(&opts(&dir, ring, NO_CREDS).with_passphrase("p1")).expect("open");
    keystore.ensure_root().expect("root");
    let passphrase = keystore.slots().into_iter().find(|slot| slot.kind == SlotKind::Passphrase).expect("p");
    assert_eq!(
        keystore.remove_slot(&passphrase.id).unwrap_err().reason(),
        format!("slot_remove_refused_last_durable:{}", passphrase.id)
    );
    assert_eq!(keystore.remove_slot("keyring").unwrap_err().reason(), "slot_remove_refused_primary:keyring");
    assert_eq!(keystore.remove_slot("nope").unwrap_err().reason(), "slot_unknown:nope");
    let recovery = keystore.add_slot(SlotRequest::Recovery).expect("second durable").slot;
    let removed = keystore.remove_slot(&passphrase.id).expect("now it may go");
    assert!(!dir.join(&removed.file).exists(), "a removed slot's wrap is destroyed");
    assert_eq!(
        keystore.remove_slot(&recovery.id).unwrap_err().reason(),
        format!("slot_remove_refused_last_durable:{}", recovery.id)
    );
    // And the manifest a new process reads agrees.
    drop(keystore);
    let ids: Vec<String> = Keystore::inspect(&opts(&dir, ring, NO_CREDS))
        .expect("inspect")
        .slots
        .into_iter()
        .map(|state| state.slot.id)
        .collect();
    assert_eq!(ids, vec!["keyring".to_string(), recovery.id]);
}

/// avell's state: keyring-only, key lost. No cryptographic way back, and the answer says so and names the
/// way forward - never `sealed_blob_refused`. And `lock` refuses to make that state on purpose.
#[test]
fn a_lost_keyring_only_vault_is_named_and_status_says_the_key_is_lost() {
    let dir = temp("keyring-only");
    let _fixture = keyring::fixture::Fixture::new();
    let ring = keyring::user_keyring();
    let forced = Keystore::options_for_test(
        Options::new(&dir).with_protection(Protection::KernelKeyring),
        Some(ring),
        Some(NO_CREDS),
    );
    for options in [&forced, &opts(&dir, ring, NO_CREDS)] {
        let mut fresh = Keystore::open(options).expect("prepare");
        let error = fresh.ensure_root().unwrap_err();
        assert!(error.reason().starts_with("vault_creation_refused_no_durable_slot:"));
        assert!(fresh.root().is_err());
        assert!(keyring::read_existing(&dir, ring).unwrap().is_none());
        assert!(!dir.join(ROOT_FILE).exists() && !dir.join(MANIFEST_FILE).exists());
    }
    // Simulate a pre-slots vault without permitting new volatile-only roots.
    let legacy = Keystore::open(&forced).expect("prepare legacy");
    let blob = legacy.wrap_root(&generate_root().unwrap(), &mut None).unwrap();
    write_0600(&dir.join(ROOT_FILE), &blob).unwrap();
    let keystore = open(&forced).expect("open legacy keyring-only");
    assert!(!dir.join(MANIFEST_FILE).exists(), "a forced protection writes the one legacy file");
    assert_eq!(
        keystore.forget_keyring_key().unwrap_err().reason().split(':').next(),
        Some("lock_refused_no_durable_slot")
    );
    let healthy = Keystore::inspect(&forced).expect("inspect");
    assert_eq!(healthy.keyring_key, "present");
    assert_eq!(healthy.durable, 0);
    assert_eq!(Keystore::ensure_durable(&forced, true).unwrap(), Durability::Volatile);
    assert!(!dir.join(MANIFEST_FILE).exists());
    drop(keystore);

    assert!(keyring::forget(&dir, ring).unwrap(), "the reboot");
    let inspected = Keystore::inspect(&forced).expect("inspect without opening");
    assert_eq!(inspected.keyring_key, "lost");
    assert!(inspected.slots[0].state.starts_with("lost"), "{}", inspected.slots[0].state);
    assert_eq!(Keystore::ensure_durable(&forced, true).unwrap(), Durability::Locked);
    assert!(!dir.join(MANIFEST_FILE).exists());
    assert_eq!(std::fs::read(dir.join(ROOT_FILE)).unwrap(), blob);
    let error = open(&forced).err().expect("locked for good");
    assert!(error.reason().starts_with("vault_keyring_lost_no_durable_slot:"), "{}", error.reason());
    assert!(error.reason().contains("wa vault reinit"));
    // Opening must not have planted a junk wrapping key (the old path created one on every open).
    assert!(keyring::read_existing(&dir, ring).expect("read").is_none());
}

#[test]
fn no_secret_reaches_the_manifest_the_options_debug_or_the_notes() {
    let dir = temp("no-secret");
    let _fixture = keyring::fixture::Fixture::new();
    let ring = keyring::user_keyring();
    let options = opts(&dir, ring, NO_CREDS).with_passphrase("very-secret-passphrase").with_recovery_code("AAAA");
    let printed = format!("{options:?}");
    assert!(!printed.contains("very-secret-passphrase") && !printed.contains("AAAA"), "{printed}");
    let keystore = open(&options.clone().with_recovery_code("")).expect("create");
    let manifest = std::fs::read_to_string(dir.join(MANIFEST_FILE)).expect("manifest");
    assert!(manifest.starts_with("wa-keystore-slots v1\nroot_id\t"), "{manifest}");
    assert!(!all_files(&dir).windows(22).any(|window| window == b"very-secret-passphrase"));
    assert!(!keystore.note().unwrap_or("").contains("very-secret-passphrase"));
}

#[test]
fn ensure_migrates_only_a_live_keyring_once_and_checks_the_same_root_after_reboot() {
    let dir = temp("ensure");
    let _fixture = keyring::fixture::Fixture::new();
    let ring = keyring::user_keyring();
    let bare = opts(&dir, ring, NO_CREDS);
    let legacy = Keystore::open(&bare).unwrap();
    let original = generate_root().unwrap();
    let blob = legacy.wrap_root(&original, &mut None).unwrap();
    write_0600(&dir.join(ROOT_FILE), &blob).unwrap();
    let supplied = bare.clone().with_passphrase("fixture only");
    assert_eq!(Keystore::ensure_durable(&supplied, false).unwrap(), Durability::Volatile);
    assert!(!dir.join(MANIFEST_FILE).exists());
    assert_eq!(Keystore::ensure_durable(&supplied, true).unwrap(), Durability::Enrolled(SlotKind::Passphrase));
    let manifest = std::fs::read(dir.join(MANIFEST_FILE)).unwrap();
    assert_eq!(Keystore::ensure_durable(&supplied, true).unwrap(), Durability::Verified(SlotKind::Passphrase));
    assert_eq!(Keystore::ensure_durable(&bare, true).unwrap(), Durability::OwnerRequired);
    assert_eq!(std::fs::read(dir.join(MANIFEST_FILE)).unwrap(), manifest);
    assert_eq!(std::fs::read(dir.join(ROOT_FILE)).unwrap(), blob);
    assert!(keyring::forget(&dir, ring).unwrap());
    assert_eq!(Keystore::ensure_durable(&supplied, false).unwrap(), Durability::Verified(SlotKind::Passphrase));
    assert!(keyring::read_existing(&dir, ring).unwrap().is_none());
    let reopened = open(&supplied).unwrap();
    assert!(reopened.root().unwrap().as_ref() == original.as_ref());
    let slot = reopened.slots().into_iter().find(|s| s.kind.durable()).unwrap();
    std::fs::remove_file(dir.join(slot.file)).unwrap();
    assert!(Keystore::ensure_durable(&supplied, true).is_err(), "a cache hit must not hide a missing wrap");
}

/// The portable slot: one 0600 file, no keyring/TPM/DPAPI - opens with no human on any OS and device.
#[test]
fn a_file_slot_opens_with_no_human_after_a_reboot_and_reseeds_the_keyring() {
    let dir = temp("file-reboot");
    let _fixture = keyring::fixture::Fixture::new();
    let ring = keyring::user_keyring();
    let mut first = Keystore::open(&opts(&dir, ring, NO_CREDS).with_passphrase("right horse")).expect("open");
    first.ensure_root().expect("root");
    let added = first.add_slot(SlotRequest::File).expect("file slot");
    assert!(added.slot.id.starts_with("file-"));
    assert_eq!(added.slot.kind, SlotKind::File);
    let keystore = std::sync::Arc::new(first);
    let sealed = keystore.for_namespace("vault").seal("k|1", b"value").expect("seal");
    drop(keystore);

    assert!(keyring::forget(&dir, ring).unwrap());
    let rebooted = open(&opts(&dir, ring, NO_CREDS)).expect("the file slot opens alone");
    assert!(rebooted.opened_by().unwrap().starts_with("file-"));
    assert!(rebooted.reseeded());
    assert!(rebooted.note().unwrap().contains("keyring_reseeded_from:file-"), "{:?}", rebooted.note());
    assert_eq!(rebooted.for_namespace("vault").open("k|1", &sealed).expect("same root").as_slice(), b"value");
    drop(rebooted);
    let fast = open(&opts(&dir, ring, NO_CREDS)).expect("fast path");
    assert_eq!(fast.opened_by(), Some("keyring"));
}

#[test]
fn a_file_slot_is_owner_only_durable_and_a_damaged_one_is_refused_by_name() {
    let dir = temp("file-durable");
    let _fixture = keyring::fixture::Fixture::new();
    let ring = keyring::user_keyring();
    let mut keystore = Keystore::open(&opts(&dir, ring, NO_CREDS).with_passphrase("p1")).expect("open");
    keystore.ensure_root().expect("root");
    let file = keystore.add_slot(SlotRequest::File).expect("file slot").slot;
    assert!(keyring::forget(&dir, ring).unwrap());

    let bare = opts(&dir, ring, NO_CREDS);
    assert_eq!(Keystore::ensure_durable(&bare, false).unwrap(), Durability::Verified(SlotKind::File));
    assert!(keyring::read_existing(&dir, ring).unwrap().is_none(), "ensure never reseeds the keyring");
    let inspected = Keystore::inspect(&bare).expect("inspect");
    let state = inspected.slots.iter().find(|state| state.slot.id == file.id).expect("slot");
    assert_eq!(state.state, "automatic");
    assert_eq!(inspected.automatic_durable, 1);
    assert_eq!(SlotKind::parse("file").unwrap(), SlotKind::File);
    assert_eq!(SlotKind::File.as_str(), "file");

    let path = dir.join(&file.file);
    let blob = std::fs::read(&path).expect("blob");
    assert_eq!(blob.len(), 32 + crate::SEALED_ROOT_LEN, "a key ahead of one sealed root");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).expect("meta").permissions().mode() & 0o777, 0o600);
    }
    let mut bad = blob.clone();
    let last = bad.len() - 1;
    bad[last] ^= 0xff;
    write_0600(&path, &bad).unwrap();
    let locked = open(&bare).err().expect("a damaged file slot cannot open");
    assert!(locked.reason().contains(&format!("{}=", file.id)), "{}", locked.reason());
    assert!(!locked.reason().contains("sealed_blob_refused"));

    write_0600(&path, &blob).unwrap();
    let mut reopened = Keystore::open(&bare).expect("open");
    reopened.ensure_root().expect("root");
    let removed = reopened.remove_slot(&file.id).expect("remove the file slot");
    assert_eq!(removed.kind, SlotKind::File);
    assert!(!path.exists(), "a removed slot's file is destroyed");
}
