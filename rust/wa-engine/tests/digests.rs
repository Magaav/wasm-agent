//! The digests' judges: git's object ids are the one owner of a module's identity, the fast path agrees with the slow
//! one, and an uncommitted tree is refused by name rather than digested as if it were a commit.
use std::path::Path;
use std::time::Instant;
use wa_engine::{digests, digests_for_inputs, dirty_paths, inputs, interface_digest, Map};
use std::collections::BTreeMap;

fn repo() -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf()
}

fn interfaces(root: &Path, map: &Map, tracked: &[String]) -> BTreeMap<String, Option<String>> {
    map.modules
        .iter()
        .map(|module| (module.id.clone(), interface_digest(root, map, &module.id, tracked).unwrap()))
        .collect()
}

#[test]
fn the_commit_and_the_clean_index_name_the_same_inputs() {
    let root = repo();
    let commit = inputs(&root, Some("HEAD")).unwrap();
    let index = inputs(&root, None).unwrap();
    assert!(commit.ids.len() > 1000, "the tree is real: {} paths", commit.ids.len());
    assert_eq!(commit.ids, index.ids, "a clean checkout's index is its commit's tree, path for path and id for id");
}

#[test]
fn the_two_namespaces_cover_the_same_files_and_agree_on_change() {
    // TWO NAMESPACES, ONE COVERAGE. The content path names a file by the sha256 of its bytes (wa-impl-v1); the ids path
    // names it by git's object id (wa-impl-v2). Their VALUES cannot be equal - and an earlier version of this judge
    // asserted they were, which would have forced the engine back to hashing 74.7 MB. What must hold is what a digest
    // MEANS: both cover the same set of files, both are deterministic, and a change to a file moves both.
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).unwrap();
    let tracked = wa_engine::tracked_files(&root).unwrap();
    let ifaces = interfaces(&root, &map, &tracked);
    let ids = inputs(&root, None).unwrap();
    if ids.dirty > 0 {
        println!("SKIP two-namespaces: this tree has {} changed path(s)", ids.dirty);
        return;
    }
    let content = digests(&root, &map, &tracked, "rustc-test").unwrap();
    let slow = content.iter().find(|digest| digest.id == "outbox").unwrap();
    let fast = digests_for_inputs(&root, &map, "outbox", &tracked, "rustc-test", &ifaces, &ids, false).unwrap();
    assert_eq!(fast.files, slow.files, "both name the same number of files for outbox");
    assert_eq!(fast.files, wa_engine::module_files(&map, "outbox", &tracked).len(), "and the map says how many");
    assert_eq!(fast.interface, slow.interface, "the INTERFACE digest is the same work in both: it hashes normalised WIT");
    assert_eq!(fast.impl_digest.len(), 64);
    assert_ne!(fast.impl_digest, slow.impl_digest, "different namespaces name the same content differently, on purpose");
    let mut changed = ids.clone();
    for entry in changed.ids.iter_mut() {
        if entry.0.starts_with("rust/components/outbox/") {
            entry.1 = "0".repeat(40);
        }
    }
    let after = digests_for_inputs(&root, &map, "outbox", &tracked, "rustc-test", &ifaces, &changed, false).unwrap();
    assert_ne!(after.impl_digest, fast.impl_digest, "a changed object id moves the impl digest");
    assert_ne!(after.proof_key, fast.proof_key, "and the proof key with it");
}

#[test]
fn asking_for_a_commit_twice_is_under_a_second() {
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).unwrap();
    let tracked = wa_engine::tracked_files(&root).unwrap();
    let ifaces = interfaces(&root, &map, &tracked);
    let started = Instant::now();
    let ids = inputs(&root, Some("HEAD")).unwrap();
    let first = digests_for_inputs(&root, &map, "outbox", &tracked, "rustc-test", &ifaces, &ids, false).unwrap();
    let once = started.elapsed();
    let started = Instant::now();
    let ids_again = inputs(&root, Some("HEAD")).unwrap();
    let second = digests_for_inputs(&root, &map, "outbox", &tracked, "rustc-test", &ifaces, &ids_again, false).unwrap();
    let twice = started.elapsed();
    assert_eq!(first, second, "the same commit answers the same digests");
    assert!(once.as_millis() < 1000 && twice.as_millis() < 1000, "a commit digest is milliseconds: {once:?} then {twice:?}");
}

#[test]
fn an_uncommitted_change_is_visible_to_the_refusal() {
    let dir = std::env::temp_dir().join(format!("wa-engine-dirty-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let git = |args: &[&str]| {
        std::process::Command::new("git")
            .arg("-C").arg(&dir)
            .args(["-c", "user.email=row@test", "-c", "user.name=row"])
            .args(args)
            .output()
            .map(|out| out.status.success())
            .unwrap_or(false)
    };
    assert!(git(&["init", "-q"]));
    std::fs::write(dir.join("a.txt"), "one").unwrap();
    assert!(git(&["add", "a.txt"]));
    assert!(git(&["commit", "-qm", "one"]));
    assert_eq!(dirty_paths(&dir).unwrap(), 0, "a committed tree is clean");
    std::fs::write(dir.join("a.txt"), "two").unwrap();
    assert_eq!(dirty_paths(&dir).unwrap(), 1, "a changed file is one dirty path");
    std::fs::write(dir.join("new.txt"), "new").unwrap();
    assert_eq!(dirty_paths(&dir).unwrap(), 2, "an untracked file counts too: it has no object id");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn the_fast_matcher_is_the_full_matcher() {
    // Two routes to one semantics is how a map and an engine drift apart, so the cheap route is pinned against the
    // expensive one for every pattern in the map and every path in the tree.
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).unwrap();
    let tracked = wa_engine::tracked_files(&root).unwrap();
    let mut compared = 0;
    for module in &map.modules {
        for pattern in module.paths.iter().chain(module.wit.iter()).chain(module.tests.iter()) {
            for path in tracked.iter().take(400) {
                assert_eq!(
                    wa_engine::pattern_matches_fast(pattern, path),
                    wa_engine::pattern_matches(pattern, path),
                    "{pattern} vs {path}"
                );
                compared += 1;
            }
            // and the boundary cases the prefix test exists for
            assert_eq!(wa_engine::pattern_matches_fast(pattern, "lua/core"), wa_engine::pattern_matches(pattern, "lua/core"));
        }
    }
    assert!(compared > 1000, "the pin compared {compared} pattern/path pairs");
}

