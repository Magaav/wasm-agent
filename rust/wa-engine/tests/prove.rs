//! The runner's judges.
//!
//! Two kinds, and the split is deliberate: the comparison, the fixture reader and the tests claim are pure and always
//! run; running a component needs one installed under WA_COMPONENTS_DIR, and its absence is a NAMED skip (the repo's
//! convention), never a silent pass.
use std::path::Path;
use std::time::Instant;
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

fn zone_fixture() -> wa_engine::prove::Fixture {
    let path = repo().join("fixtures/tz/zone-answers-tz-when-it-is-set.json");
    serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap()
}

#[test]
fn zone_requires_the_id_and_source_to_agree() {
    use serde_json::json;
    let fixture = zone_fixture();
    assert_eq!(fixture.tool, "zone");
    let accepts = |answer| matches(&fixture.expect, &answer);
    for source in ["tz_env", "localtime", "etc_timezone"] {
        assert!(accepts(json!({"source": source, "id": "UTC"})), "{source}");
        assert!(!accepts(json!({"source": source, "id": null})), "{source}");
    }
    for source in ["tz_env_rule", "tz_env_unknown", "none"] {
        assert!(accepts(json!({"source": source, "id": null})), "{source}");
        assert!(!accepts(json!({"source": source, "id": "UTC"})), "{source}");
    }
    for source in ["TZ", "/etc/localtime", "/etc/timezone", "bogus"] {
        assert!(!accepts(json!({"source": source, "id": "UTC"})), "{source}");
    }
    assert!(!accepts(json!({"source": "none"})));
    assert!(!accepts(json!({"source": "tz_env", "id": 0})));
    assert!(!accepts(json!({"id": null})));
}

#[test]
fn the_pilot_declares_fixtures_as_tests_and_they_are_well_formed() {
    let root = repo();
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
    // A PROOF IS OF A COMMIT OR OF A CLEAN TREE: on a developer's dirty worktree the engine refuses, correctly, so this
    // judge says it did not run rather than failing on the worktree it was pointed at.
    if wa_engine::dirty_paths(&repo()).unwrap_or(1) > 0 {
        println!("SKIP prove-outbox-in-process: the worktree has uncommitted changes, and a proof is of a commit");
        return;
    }
    let components = std::env::var("WA_COMPONENTS_DIR").unwrap_or_default();
    if !Path::new(&components).join("outbox.wasm").is_file() {
        println!("SKIP prove-outbox-in-process: no outbox.wasm under WA_COMPONENTS_DIR ({components}); the gate builds it");
        return;
    }
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).unwrap();
    let store_dir = std::env::temp_dir().join(format!("wa-engine-store-{}", std::process::id()));
    let store = wa_engine::Store::at(&store_dir);
    let report = wa_engine::prove::prove(&root, &map, "outbox", "rustc-test", &store, false).unwrap();
    assert_eq!(report.verdict, "green", "outbox's own fixtures hold: {:?}", report.outcomes);
    assert!(report.ms < 10_000, "a module proof is seconds, not minutes: {} ms", report.ms);
    let record = std::fs::read_to_string(report.record.clone().unwrap()).unwrap();
    assert!(record.contains("\"tests\""), "the record carries the tests digest, which is part of the proof key: {record}");
    assert!(record.contains("\"prover\""), "and the prover, so another engine's record is not mistaken for this one");
    let _ = std::fs::remove_dir_all(&store_dir);
}

#[test]
fn a_second_proof_answers_from_the_record_and_runs_nothing() {
    let components = std::env::var("WA_COMPONENTS_DIR").unwrap_or_default();
    if !Path::new(&components).join("outbox.wasm").is_file() {
        println!("SKIP prove-cache: no outbox.wasm under WA_COMPONENTS_DIR ({components})");
        return;
    }
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).unwrap();
    let store_dir = std::env::temp_dir().join(format!("wa-engine-cache-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&store_dir);
    let store = wa_engine::Store::at(&store_dir);
    let first = wa_engine::prove::prove(&root, &map, "outbox", "rustc-test", &store, false).unwrap();
    assert!(!first.cached, "the first proof runs the fixtures");
    assert_eq!(first.verdict, "green");
    let started = Instant::now();
    let second = wa_engine::prove::prove(&root, &map, "outbox", "rustc-test", &store, false).unwrap();
    let spent = started.elapsed();
    assert!(second.cached, "the second is answered from the record under the same proof key");
    assert_eq!(second.proof_key, first.proof_key, "the same inputs are the same key");
    assert_eq!(second.verdict, first.verdict, "and the same verdict");
    assert!(second.outcomes.is_empty(), "no fixture ran the second time");
    assert!(spent.as_millis() < 1000, "asked twice is under a second: {spent:?}");
    let refreshed = wa_engine::prove::prove(&root, &map, "outbox", "rustc-test", &store, true).unwrap();
    assert!(!refreshed.cached, "--refresh is the one way to run the fixtures again");
    let _ = std::fs::remove_dir_all(&store_dir);
}

// A SCENE: calls that must happen before the promise is pinned. The two judges below are the whole contract of the
// feature - a scene that succeeds changes nothing about the pinned call, and a scene that fails is REFUSED by name
// rather than quietly turning the fixture into a proof of nothing.
#[test]
fn a_scene_step_that_fails_refuses_the_fixture_by_name() {
    use wa_engine::prove::{run_one, Fixture, Step};
    let components = std::env::var("WA_COMPONENTS_DIR").unwrap_or_default();
    if !Path::new(&components).join("tz.wasm").is_file() {
        println!("SKIP scene-refusal: no tz.wasm under WA_COMPONENTS_DIR ({components})");
        return;
    }
    let dir = repo().join("rust/components/tz");
    let fixture = Fixture {
        name: "a scene whose first step cannot happen".into(),
        tool: "zone".into(),
        arguments: serde_json::json!({}),
        expect: serde_json::json!({}),
        why: None,
        steps: vec![Step { tool: "no_such_tool_in_this_component".into(), arguments: serde_json::json!({}) }],
        sandbox: None,
    };
    let outcome = run_one("tz", &fixture, &dir);
    assert!(!outcome.ok, "a fixture whose setup did not happen is not a pass");
    assert!(outcome.detail.contains("scene step 1") && outcome.detail.contains("no_such_tool_in_this_component"),
        "the refusal names the step and the tool: {}", outcome.detail);
}

#[test]
fn a_scene_that_succeeds_keeps_the_pinned_promise_unchanged() {
    use wa_engine::prove::{run_one, Fixture, Step};
    let components = std::env::var("WA_COMPONENTS_DIR").unwrap_or_default();
    if !Path::new(&components).join("tz.wasm").is_file() {
        println!("SKIP scene-success: no tz.wasm under WA_COMPONENTS_DIR ({components})");
        return;
    }
    let pinned = serde_json::json!({"id": {"$type": ["string", "null"]}, "source": {"$one_of": ["TZ", "/etc/localtime", "/etc/timezone", "none"]}});
    let plain = fixture_with(pinned.clone(), Vec::new());
    let with_scene = fixture_with(pinned.clone(), vec![Step { tool: "zone".into(), arguments: serde_json::json!({}) }]);
    assert!(plain.ok && with_scene.ok, "both pass: plain {} / scene {}", plain.detail, with_scene.detail);
    assert_eq!(plain.answer, with_scene.answer, "a scene does not change what the pinned call answers");
    fn fixture_with(expect: serde_json::Value, steps: Vec<Step>) -> wa_engine::prove::Outcome {
        let fixture = Fixture { name: "the pinned call".into(), tool: "zone".into(), arguments: serde_json::json!({}), expect, why: None, steps, sandbox: None };
        run_one("tz", &fixture, &repo().join("rust/components/tz"))
    }
}

#[test]
fn outbox_path_dependency_change_cannot_inherit_a_green_proof() {
    use std::fs;
    use wa_engine::{digest_of, prove::prove_in, Store};

    let components = std::env::var("WA_COMPONENTS_DIR").unwrap_or_default();
    let installed = Path::new(&components).join("outbox.wasm");
    if !installed.is_file() {
        println!("SKIP outbox-path-dependency: no outbox.wasm under WA_COMPONENTS_DIR");
        return;
    }
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).unwrap();
    let dir = std::env::temp_dir().join(format!("wa-outbox-candidate-{}", std::process::id()));
    fs::create_dir(&dir).unwrap();
    let store = Store::at(dir.join("store"));
    let prove = |refresh| prove_in(&root, &map, "outbox", "rustc-test", &store, refresh, &dir);
    let wasm = dir.join("outbox.wasm");
    let pin = dir.join("outbox.wasm.sha256");
    let manifest = dir.join("outbox.json");
    let mut bytes = fs::read(installed).unwrap();
    fs::write(&wasm, &bytes).unwrap();
    fs::write(&pin, digest_of(&bytes)).unwrap();
    fs::copy(root.join("rust/components/outbox/manifest.json"), &manifest).unwrap();
    let green = prove(false).unwrap();
    assert_eq!(green.verdict, "green");
    assert_eq!(green.artifact_sha256, digest_of(&bytes));
    assert!(prove(false).unwrap().cached);

    // Reproduce the effect of rebuilding just wa-whatsapp-outbox (outside the
    // module's paths) without requiring a nested Cargo build or a WASI SDK.
    // Replace its error literal in-place, keeping a valid, runnable component.
    let at = bytes.windows(8).position(|w| w == b"bad_chat").unwrap();
    bytes[at..at + 8].copy_from_slice(b"new_chat");
    fs::write(&wasm, &bytes).unwrap();
    assert!(format!("{:#}", prove(false).unwrap_err()).contains("component_hash_mismatch"));
    fs::write(&pin, digest_of(&bytes)).unwrap();
    let red = prove(false).unwrap();
    assert!(!red.cached);
    assert_ne!(green.proof_key, red.proof_key);
    assert_eq!(green.tests, red.tests);
    assert_eq!(red.artifact_sha256, digest_of(&bytes));
    assert_eq!(red.verdict, "red");
    assert_eq!(red.failed, 1);
    assert!(red.outcomes.iter().any(|o| !o.ok && o.answer["code"] == "new_chat"));
    let repeat = prove(false).unwrap();
    assert!(repeat.cached);
    assert_eq!(repeat.verdict, "red");
    assert_eq!(prove(true).unwrap().verdict, red.verdict);

    // A misplaced old green, even in a record bearing the new lookup key, is not evidence.
    let read = |path| serde_json::from_slice::<serde_json::Value>(&fs::read(path).unwrap()).unwrap();
    let mut wrong = read(green.record.unwrap());
    assert_eq!(wrong["artifact_sha256"], green.artifact_sha256);
    wrong["proof_key"] = red.proof_key.clone().into();
    fs::write(red.record.unwrap(), wrong.to_string()).unwrap();
    let repaired = prove(false).unwrap();
    assert!(!repaired.cached);
    assert_eq!(repaired.verdict, "red");

    let mut changed = read(manifest.clone());
    changed["description"] = "different installed manifest".into();
    fs::write(&manifest, changed.to_string()).unwrap();
    assert_ne!(prove(false).unwrap().proof_key, red.proof_key);
    fs::remove_file(manifest).unwrap();
    assert!(prove(false).is_err());
    fs::remove_file(wasm).unwrap();
    assert!(format!("{:#}", prove(false).unwrap_err()).contains("component_not_installed"));
    fs::remove_dir_all(dir).unwrap();
}
