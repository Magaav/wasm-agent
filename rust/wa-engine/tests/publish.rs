//! The publish judges: a second publish uploads nothing, a lock naming a module nobody built is refused BEFORE any
//! copy, and a module kind with no artifact is named rather than silently skipped.
use std::path::Path;
use wa_engine::lock::{self, body_digest, Entry, Lock, LOCK_V};
use wa_engine::publish;
use wa_engine::Map;

fn map() -> Map {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf();
    Map::load(&root.join("factory/module-map.json")).unwrap()
}

fn entry(id: &str, impl_digest: &str) -> Entry {
    Entry { id: id.to_string(), impl_digest: impl_digest.to_string(), interface: None, proof_key: "f".repeat(64), files: 1 }
}

fn lock_of(entries: Vec<Entry>) -> Lock {
    let mut lock = Lock { v: LOCK_V, commit: "a".repeat(40), paths: 1, toolchain: "rustc-test".into(), engine: "e".repeat(64), modules: entries, digest: String::new() };
    lock.digest = body_digest(&lock).unwrap();
    lock
}

#[test]
fn a_second_publish_uploads_nothing() {
    let dir = std::env::temp_dir().join(format!("wa-publish-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let store = wa_engine::Store::at(dir.join("store"));
    let channel = dir.join("channel");
    let impl_digest = "1".repeat(64);
    store.put_over("artifacts", &impl_digest, b"wasm bytes for outbox").unwrap();
    let lock = lock_of(vec![entry("outbox", &impl_digest)]);
    let first = publish::publish(&map(), &lock, &store, &channel, None).unwrap();
    assert_eq!(first.uploaded, vec!["outbox".to_string()], "the first publish uploads the module");
    let target = publish::channel_path(&channel, "outbox", &impl_digest);
    assert_eq!(std::fs::read(&target).unwrap(), b"wasm bytes for outbox", "and the channel holds exactly those bytes");
    let missing = dir.join("missing");
    std::fs::write(&missing, "obsolete\n").unwrap();
    let second = publish::publish_with_missing(&map(), &lock, &store, &channel, None, Some(&missing)).unwrap();
    assert_eq!(std::fs::read_to_string(missing).unwrap(), "");
    assert!(second.uploaded.is_empty(), "a second publish of the same lock uploads nothing: {:?}", second.uploaded);
    assert_eq!(second.already, vec!["outbox".to_string()], "it says what the channel already had");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_lock_naming_a_module_nobody_built_is_refused_before_any_copy() {
    let dir = std::env::temp_dir().join(format!("wa-publish2-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let store = wa_engine::Store::at(dir.join("store"));
    let channel = dir.join("channel");
    let built = "2".repeat(64);
    store.put_over("artifacts", &built, b"built").unwrap();
    // outbox has an artifact, tz does not: the refusal must come before outbox is copied.
    let lock = lock_of(vec![entry("outbox", &built), entry("tz", &"3".repeat(64))]);
    let missing = dir.join("missing");
    let why = format!("{:?}", publish::publish_with_missing(&map(), &lock, &store, &channel, None, Some(&missing)).err());
    assert_eq!(std::fs::read_to_string(&missing).unwrap(), "tz\n");
    assert!(why.contains("tz"), "the module without an artifact is named: {why}");
    assert!(why.contains("nothing was uploaded"), "and the refusal says so: {why}");
    assert!(!publish::channel_path(&channel, "outbox", &built).exists(), "nothing was copied, not even the module that could be");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_module_with_no_artifact_kind_is_named_not_skipped() {
    let dir = std::env::temp_dir().join(format!("wa-publish3-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let store = wa_engine::Store::at(dir.join("store"));
    let channel = dir.join("channel");
    let lock = lock_of(vec![entry("lua-core", &"4".repeat(64))]);
    let report = publish::publish(&map(), &lock, &store, &channel, None).unwrap();
    assert_eq!(report.not_artifact, vec!["lua-core".to_string()], "a kind with no artifact is counted and named");
    assert!(report.uploaded.is_empty());
    let _ = std::fs::remove_dir_all(&dir);
}
