//! The release judges: staging is the lock's folder (not the run's), the pointer makes a staged release live, the same
//! move back is the rollback, and a pointer may never name something that is not there or that lies about its lock.
use std::path::Path;
use wa_engine::lock::{self, body_digest, Entry, Lock, LOCK_V};
use wa_engine::release;

fn lock_of(entries: Vec<Entry>) -> Lock {
    let mut lock = Lock { v: LOCK_V, commit: "a".repeat(40), paths: 1, toolchain: "rustc-test".into(), engine: "e".repeat(64), modules: entries, digest: String::new() };
    lock.digest = body_digest(&lock).unwrap();
    lock
}

fn entry(id: &str, impl_digest: &str) -> Entry {
    Entry { id: id.to_string(), impl_digest: impl_digest.into(), interface: None, proof_key: "f".repeat(64), files: 1 }
}

fn map() -> wa_engine::Map {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf();
    wa_engine::Map::load(&root.join("factory/module-map.json")).unwrap()
}

#[test]
fn staging_is_the_locks_folder_and_a_second_stage_changes_nothing() {
    let dir = std::env::temp_dir().join(format!("wa-release-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let channel = dir.join("channel");
    let releases = dir.join("releases");
    let impl_digest = "5".repeat(64);
    // the channel holds the artifact publish would have put there
    let target = wa_engine::publish::channel_path(&channel, "outbox", &impl_digest);
    std::fs::create_dir_all(target.parent().unwrap()).unwrap();
    std::fs::write(&target, b"outbox wasm").unwrap();
    let lock = lock_of(vec![entry("outbox", &impl_digest)]);
    let (folder, fresh) = release::stage(&map(), &lock, &channel, &releases).unwrap();
    assert!(fresh, "the first stage writes the folder");
    assert_eq!(folder.file_name().unwrap().to_str().unwrap(), lock.digest, "the folder is named by the lock's own digest");
    assert!(folder.join("release.json").is_file() && folder.join("lock.json").is_file(), "the release and its lock travel together");
    let copy = folder.join("outbox").join(format!("{impl_digest}.wasm"));
    assert_eq!(std::fs::read(&copy).unwrap(), b"outbox wasm", "the artifact is copied, not linked");
    let (again, fresh_again) = release::stage(&map(), &lock, &channel, &releases).unwrap();
    assert_eq!(again, folder);
    assert!(!fresh_again, "staging the same lock twice is a no-op");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn the_pointer_moves_forward_and_the_same_move_back_is_the_rollback() {
    let dir = std::env::temp_dir().join(format!("wa-release2-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let state = dir.join("state");
    let releases = dir.join("releases");
    for digest in ["a".repeat(64), "b".repeat(64)] {
        let folder = releases.join(&digest);
        std::fs::create_dir_all(&folder).unwrap();
        let release_record = serde_json::json!({"v": 1, "lock_digest": digest, "commit": "c".repeat(40), "modules": ["outbox"]});
        std::fs::write(folder.join("release.json"), release_record.to_string()).unwrap();
    }
    assert_eq!(release::current(&state).unwrap(), None, "nothing is live before the first move");
    release::activate(&state, &releases, &"a".repeat(64)).unwrap();
    assert_eq!(release::current(&state).unwrap(), Some("a".repeat(64)));
    release::activate(&state, &releases, &"b".repeat(64)).unwrap();
    assert_eq!(release::current(&state).unwrap(), Some("b".repeat(64)), "a second move is the new release");
    release::activate(&state, &releases, &"a".repeat(64)).unwrap();
    assert_eq!(release::current(&state).unwrap(), Some("a".repeat(64)), "and the same call back is the rollback");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_pointer_that_names_nothing_or_lies_is_refused() {
    let dir = std::env::temp_dir().join(format!("wa-release3-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let state = dir.join("state");
    let releases = dir.join("releases");
    let why = format!("{:?}", release::activate(&state, &releases, &"c".repeat(64)).err());
    assert!(why.contains("no staged release"), "a folder that is not there is refused: {why}");
    // a folder whose record names another lock
    let folder = releases.join("d".repeat(64));
    std::fs::create_dir_all(&folder).unwrap();
    std::fs::write(folder.join("release.json"), serde_json::json!({"v": 1, "lock_digest": "e".repeat(64), "commit": "c".repeat(40), "modules": []}).to_string()).unwrap();
    let why = format!("{:?}", release::activate(&state, &releases, &"d".repeat(64)).err());
    assert!(why.contains("lies about its lock"), "a folder that disagrees with its own record is refused: {why}");
    let _ = std::fs::remove_dir_all(&dir);
}

// INSTALL: the step that turns a content-addressed release into a directory a node can read. Measured 08/12: a fresh
// node pointed straight at a staged release answered zone_source=tz_component_absent, while the same node pointed at an
// ordinary components directory answered from the component.
fn staged(dir: &Path, id: &str, impl_digest: &str, bytes: &[u8]) -> Lock {
    let releases = dir.join("releases");
    let lock = lock_of(vec![entry(id, impl_digest)]);
    let folder = release::folder_for(&releases, &lock.digest);
    std::fs::create_dir_all(folder.join(id)).unwrap();
    std::fs::write(folder.join(id).join(format!("{impl_digest}.wasm")), bytes).unwrap();
    let mut pins = std::collections::BTreeMap::new();
    pins.insert(id.to_string(), release::bytes_pin(&folder.join(id).join(format!("{impl_digest}.wasm"))).unwrap());
    let record = release::Release { v: release::RELEASE_V, lock_digest: lock.digest.clone(), commit: lock.commit.clone(), modules: vec![id.to_string()], pins };
    std::fs::write(folder.join("release.json"), serde_json::to_vec(&record).unwrap()).unwrap();
    std::fs::write(folder.join("lock.json"), serde_json::to_vec(&lock).unwrap()).unwrap();
    lock
}

#[test]
fn install_from_a_staged_release_writes_what_a_loader_reads() {
    use sha2::Digest;
    let dir = std::env::temp_dir().join(format!("wa-install-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let bytes = b"the component bytes";
    let mut hasher = sha2::Sha256::new();
    hasher.update(bytes);
    let digest: String = hasher.finalize().iter().map(|byte| format!("{byte:02x}")).collect();
    let lock = staged(&dir, "tz", &digest, bytes);
    let folder = release::folder_for(&dir.join("releases"), &lock.digest);
    let into = dir.join("components");
    let tree = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf();
    let written = release::install(&lock, &tree, &folder, &into).unwrap();
    assert_eq!(written, 1, "one module installed");
    assert_eq!(std::fs::read(into.join("tz.wasm")).unwrap(), bytes, "the bytes are the release bytes");
    let pin = std::fs::read_to_string(into.join("tz.wasm.sha256")).unwrap();
    assert!(pin.starts_with(&digest), "the pin is the digest the folder name claims: {pin}");
    assert!(into.join("tz.json").is_file(), "the manifest sits beside the artifact, named as the loader expects");
}

#[test]
fn install_refuses_a_module_the_record_names_with_no_artifact() {
    let dir = std::env::temp_dir().join(format!("wa-install-missing-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let digest = "7".repeat(64);
    let lock = staged(&dir, "tz", &digest, b"x");
    let folder = release::folder_for(&dir.join("releases"), &lock.digest);
    std::fs::remove_dir_all(folder.join("tz")).unwrap();
    let tree = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf();
    let error = format!("{:#}", release::install(&lock, &tree, &folder, &dir.join("components")).unwrap_err());
    assert!(error.contains("tz") && error.contains("no artifact"), "the refusal names the module: {error}");
}

#[test]
fn install_twice_is_the_same_bytes() {
    use sha2::Digest;
    let dir = std::env::temp_dir().join(format!("wa-install-twice-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let bytes = b"stable";
    let mut hasher = sha2::Sha256::new();
    hasher.update(bytes);
    let digest: String = hasher.finalize().iter().map(|byte| format!("{byte:02x}")).collect();
    let lock = staged(&dir, "tz", &digest, bytes);
    let folder = release::folder_for(&dir.join("releases"), &lock.digest);
    let tree = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf();
    let into = dir.join("components");
    release::install(&lock, &tree, &folder, &into).unwrap();
    let first = std::fs::read(into.join("tz.wasm")).unwrap();
    let pin = std::fs::read_to_string(into.join("tz.wasm.sha256")).unwrap();
    let written = release::install(&lock, &tree, &folder, &into).unwrap();
    assert_eq!(written, 1, "a second install writes again and says so");
    assert_eq!(std::fs::read(into.join("tz.wasm")).unwrap(), first, "same bytes");
    assert_eq!(std::fs::read_to_string(into.join("tz.wasm.sha256")).unwrap(), pin, "same pin");
}

#[test]
fn install_refuses_a_release_whose_bytes_were_tampered() {
    let dir = std::env::temp_dir().join(format!("wa-install-tampered-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let lock = staged(&dir, "tz", &"a".repeat(64), b"the bytes the release recorded");
    let folder = release::folder_for(&dir.join("releases"), &lock.digest);
    let artifact = folder.join("tz").join(format!("{}.wasm", "a".repeat(64)));
    std::fs::write(&artifact, b"the bytes the release recorded but one").unwrap();
    let tree = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf();
    let error = format!("{:#}", release::install(&lock, &tree, &folder, &dir.join("components")).unwrap_err());
    assert!(error.contains("tz") && error.contains("recorded"), "the refusal names the module and what it found: {error}");
}

#[test]
fn a_release_staged_before_pins_existed_still_installs() {
    let dir = std::env::temp_dir().join(format!("wa-install-unpinned-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let lock = staged(&dir, "tz", &"b".repeat(64), b"old bytes");
    let folder = release::folder_for(&dir.join("releases"), &lock.digest);
    let old = serde_json::json!({"v": release::RELEASE_V, "lock_digest": lock.digest.clone(), "commit": lock.commit.clone(), "modules": ["tz"]});
    std::fs::write(folder.join("release.json"), serde_json::to_vec(&old).unwrap()).unwrap();
    let tree = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf();
    let written = release::install(&lock, &tree, &folder, &dir.join("components")).unwrap();
    assert_eq!(written, 1, "an unpinned release installs: refusing it would break every folder staged before this field");
}
