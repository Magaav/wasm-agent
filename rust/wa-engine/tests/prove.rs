//! The runner's judges.
//!
//! Two kinds, and the split is deliberate: the comparison, the fixture reader and the tests claim are pure and always
//! run; running a component needs one installed under WA_COMPONENTS_DIR, and its absence is a NAMED skip (the repo's
//! convention), never a silent pass.
use std::path::Path;
use wa_engine::prove::{load_fixtures, matches, test_files};
use wa_engine::Map;

fn repo() -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf()
}

#[test]
fn expect_is_a_subset_of_the_answer_and_not_its_whole_clothing() {
    let answer = serde_json::json!({"ok": true, "chat": "1@s.whatsapp.net", "nested": {"a": 1, "b": 2}});
    assert!(matches(&serde_json::json!({"ok": true}), &answer));
    assert!(matches(&serde_json::json!({"nested": {"a": 1}}), &answer));
    assert!(!matches(&serde_json::json!({"nested": {"a": 2}}), &answer));
    assert!(!matches(&serde_json::json!({"absent": 1}), &answer));
    assert!(!matches(&serde_json::json!([1, 2]), &serde_json::json!([1])));
}

#[test]
fn the_pilot_declares_fixtures_as_tests_and_they_are_well_formed() {
    let root = repo();
    // A PROOF IS OF A COMMIT OR OF A CLEAN TREE, so a judge that runs against a developer's uncommitted worktree
    // would be testing the worktree, not the engine: the engine refuses, correctly, and this says so by name.
    if wa_engine::dirty_paths(&root).unwrap_or(1) > 0 {
        println!("SKIP prove-outbox-in-process: the worktree has uncommitted changes, and a proof is of a commit");
        return;
    }
    let map = Map::load(&root.join("factory/module-map.json")).unwrap();
    let tracked = wa_engine::tracked_files(&root).unwrap();
    let files = test_files(&map, "outbox", &tracked);
    assert!(files.len() >= 4, "outbox's tests claim names {} files", files.len());
    assert!(files.iter().all(|path| path.starts_with("fixtures/outbox/")), "they live under fixtures/outbox/: {files:?}");
    let fixtures = load_fixtures(&root, &map, "outbox", &tracked).unwrap();
    for (path, fixture) in &fixtures {
        assert!(!fixture.name.is_empty() && !fixture.tool.is_empty(), "{path}");
        assert!(fixture.expect.is_object(), "{path} expects an object");
        assert!(fixture.why.is_some(), "{path} says why it exists");
    }
    let tools: Vec<&str> = fixtures.iter().map(|(_, fixture)| fixture.tool.as_str()).collect();
    for tool in ["validate", "chat", "outcome"] {
        assert!(tools.contains(&tool), "the fixtures cover {tool}: {tools:?}");
    }
}

#[test]
fn a_module_that_declares_no_tests_has_nothing_to_prove() {
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).unwrap();
    let tracked = wa_engine::tracked_files(&root).unwrap();
    assert!(test_files(&map, "lua-core", &tracked).is_empty(), "lua-core declares no tests claim yet");
}

#[test]
fn a_file_that_is_not_a_fixture_is_refused_by_name() {
    let dir = std::env::temp_dir().join(format!("wa-engine-fixtures-{}", std::process::id()));
    std::fs::create_dir_all(dir.join("fixtures/x")).unwrap();
    std::fs::write(dir.join("fixtures/x/bad.json"), "{\"name\": \"x\"}").unwrap();
    let mut map = Map::load(&repo().join("factory/module-map.json")).unwrap();
    let module = map.modules.iter_mut().find(|module| module.id == "outbox").unwrap();
    module.tests = vec!["fixtures/x/**".to_string()];
    let tracked = vec!["fixtures/x/bad.json".to_string()];
    let why = format!("{:?}", load_fixtures(&dir, &map, "outbox", &tracked).err());
    assert!(why.contains("is not a fixture"), "refused, not skipped: {why}");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn the_pilot_component_is_proved_in_process_when_one_is_installed() {
    let components = std::env::var("WA_COMPONENTS_DIR").unwrap_or_default();
    if !Path::new(&components).join("outbox.wasm").is_file() {
        println!("SKIP prove-outbox-in-process: no outbox.wasm under WA_COMPONENTS_DIR ({components}); the gate builds it");
        return;
    }
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).unwrap();
    let store_dir = std::env::temp_dir().join(format!("wa-engine-store-{}", std::process::id()));
    let store = wa_engine::Store::at(&store_dir);
    let report = wa_engine::prove::prove(&root, &map, "outbox", "rustc-test", &store).unwrap();
    assert_eq!(report.verdict, "green", "outbox's own fixtures hold: {:?}", report.outcomes);
    assert!(report.ms < 10_000, "a module proof is seconds, not minutes: {} ms", report.ms);
    let record = std::fs::read_to_string(report.record.clone().unwrap()).unwrap();
    assert!(record.contains("\"tests\""), "the record carries the tests digest, which is part of the proof key: {record}");
    assert!(record.contains("\"prover\""), "and the prover, so another engine's record is not mistaken for this one");
    let _ = std::fs::remove_dir_all(&store_dir);
}
