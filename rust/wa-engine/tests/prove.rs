//! The runner's judges.
//!
//! Two kinds, and the split is deliberate: the comparison and the fixture reader are pure and always run; running a
//! component needs one installed under WA_COMPONENTS_DIR, and its absence is a NAMED skip (the repo's convention),
//! never a silent pass.
use std::path::Path;
use wa_engine::prove::{load_fixtures, matches, module_dir};
use wa_engine::Map;

fn repo() -> std::path::PathBuf {
    // rust/wa-engine -> the repository root
    Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf()
}

#[test]
fn expect_is_a_subset_of_the_answer_and_not_its_whole_clothing() {
    let answer = serde_json::json!({"ok": true, "chat": "1@s.whatsapp.net", "queue": "outbox", "nested": {"a": 1, "b": 2}});
    assert!(matches(&serde_json::json!({"ok": true}), &answer), "one key is enough");
    assert!(matches(&serde_json::json!({"nested": {"a": 1}}), &answer), "objects recurse");
    assert!(!matches(&serde_json::json!({"nested": {"a": 2}}), &answer), "a named value must match");
    assert!(!matches(&serde_json::json!({"absent": 1}), &answer), "a key the answer does not carry fails");
    assert!(!matches(&serde_json::json!([1, 2]), &serde_json::json!([1])), "arrays are the same length");
    assert!(matches(&serde_json::json!([1]), &serde_json::json!([1])));
}

#[test]
fn the_pilot_module_declares_fixtures_and_they_are_well_formed() {
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).unwrap();
    let dir = module_dir(&root, &map, "outbox").unwrap();
    assert_eq!(dir.file_name().unwrap(), "outbox");
    let fixtures = load_fixtures(&dir).unwrap();
    assert!(fixtures.len() >= 4, "outbox declares {} fixtures", fixtures.len());
    for fixture in &fixtures {
        assert!(!fixture.name.is_empty() && !fixture.tool.is_empty());
        assert!(fixture.expect.is_object(), "{} expects an object", fixture.name);
        assert!(fixture.why.is_some(), "{} says why it exists", fixture.name);
    }
    let tools: Vec<&str> = fixtures.iter().map(|fixture| fixture.tool.as_str()).collect();
    for tool in ["validate", "chat", "outcome"] {
        assert!(tools.contains(&tool), "the fixtures cover {tool}: {tools:?}");
    }
}

#[test]
fn a_malformed_fixture_is_refused_by_name() {
    let dir = std::env::temp_dir().join(format!("wa-engine-fixtures-{}", std::process::id()));
    std::fs::create_dir_all(dir.join("fixtures")).unwrap();
    std::fs::write(dir.join("fixtures/bad.json"), "{\"name\": \"x\"}").unwrap();
    let why = format!("{:?}", load_fixtures(&dir).err());
    assert!(why.contains("is not a fixture"), "a fixture without a tool is refused, not skipped: {why}");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn the_pilot_component_is_proved_in_process_when_one_is_installed() {
    let components = std::env::var("WA_COMPONENTS_DIR").unwrap_or_default();
    if !Path::new(&components).join("outbox.wasm").is_file() {
        // A named hole, in the repo's convention: the row did not run and says so where a skip is read.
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
    assert!(report.record.is_some(), "the proof left a record under its proof key");
    let _ = std::fs::remove_dir_all(&store_dir);
}
