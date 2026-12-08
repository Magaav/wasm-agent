//! The lock's judges: it covers the map, it is deterministic, an edit to it is refused by name, and a lock naming a
//! proof the store does not have cannot be released.
use std::path::Path;
use wa_engine::lock::{self, body_digest};
use wa_engine::Map;

fn repo() -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf()
}

fn clean() -> bool {
    wa_engine::dirty_paths(&repo()).unwrap_or(1) == 0
}

#[test]
fn a_lock_covers_every_module_in_the_map_once() {
    if !clean() {
        println!("SKIP lock-covers-the-map: the worktree has uncommitted changes, and a lock names a commit");
        return;
    }
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).unwrap();
    let lock = lock::build(&root, &map, "rustc-test").unwrap();
    assert_eq!(lock.modules.len(), map.modules.len(), "one entry per module");
    let mut ids: Vec<&str> = lock.modules.iter().map(|entry| entry.id.as_str()).collect();
    let sorted = ids.clone();
    ids.sort_unstable();
    ids.dedup();
    assert_eq!(ids.len(), lock.modules.len(), "no module appears twice");
    assert_eq!(ids.len(), sorted.len());
    assert!(lock.engine.len() == 64, "the lock names the engine that built it");
    assert_eq!(body_digest(&lock).unwrap(), lock.digest, "the body matches its own digest");
}

#[test]
fn a_lock_is_deterministic_and_an_edit_is_refused_by_name() {
    if !clean() {
        println!("SKIP lock-deterministic: the worktree has uncommitted changes");
        return;
    }
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).unwrap();
    let first = lock::build(&root, &map, "rustc-test").unwrap();
    let second = lock::build(&root, &map, "rustc-test").unwrap();
    assert_eq!(first.digest, second.digest, "the same tree is the same lock");
    let mut edited = first.clone();
    edited.modules[0].proof_key = "0".repeat(64);
    let store = wa_engine::Store::at(std::env::temp_dir().join(format!("wa-lock-store-{}", std::process::id())));
    let why = format!("{:?}", lock::verify(&edited, &store, &[]).err());
    assert!(why.contains("edited after it was built"), "an edited lock is refused by name: {why}");
}

#[test]
fn a_lock_naming_an_unproved_module_cannot_be_released() {
    let store_dir = std::env::temp_dir().join(format!("wa-lock-store2-{}", std::process::id()));
    let store = wa_engine::Store::at(&store_dir);
    let lock = lock::Lock {
        v: lock::LOCK_V,
        commit: "a".repeat(40),
        paths: 2,
        toolchain: "rustc-test".into(),
        engine: "e".repeat(64),
        modules: vec![
            lock::Entry { id: "outbox".into(), impl_digest: "b".repeat(64), interface: None, proof_key: "c".repeat(64), files: 3 },
            lock::Entry { id: "tz".into(), impl_digest: "d".repeat(64), interface: None, proof_key: "0".repeat(64), files: 1 },
        ],
        digest: String::new(),
    };
    let mut lock = lock;
    lock.digest = body_digest(&lock).unwrap();
    // nothing proved: both are named
    let why = format!("{:?}", lock::verify(&lock, &store, &[]).err());
    assert!(why.contains("outbox") && why.contains("tz"), "every unproved module is named: {why}");
    // prove one of them (a record under its proof key) and require only that one
    store.put_over("proofs", &"c".repeat(64), b"{\"verdict\":\"green\",\"prover\":\"x\"}").unwrap();
    assert!(lock::verify(&lock, &store, &["outbox".to_string()]).is_ok(), "a proved module passes on its own");
    let why = format!("{:?}", lock::verify(&lock, &store, &["tz".to_string()]).err());
    assert!(why.contains("tz"), "and the unproved one is still refused: {why}");
    let _ = std::fs::remove_dir_all(&store_dir);
}
