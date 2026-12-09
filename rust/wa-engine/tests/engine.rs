//! The engine's judges (Victor's done-criteria, as tests rather than claims).
//!
//! Each one is the deliberate-break judge the brief asks for: a break inside a module must move only that module's
//! proof, a break of its INTERFACE must move it and its direct dependents and nothing else, and asking twice must cost
//! nothing. They run on fixture trees in a temp directory, so they are hermetic and finish in milliseconds - the two
//! properties the old path's 476 s proof and its node-per-test rows did not have.
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;
use wa_engine::*;

const MAP_JSON: &str = r#"{
  "version": 1,
  "modules": [
    {"id": "a", "kind": "wasi-component", "paths": ["a/**"], "wit": ["wit/a/"]},
    {"id": "b", "kind": "wasi-component", "paths": ["b/**"], "wit": ["wit/b/"], "imports": ["a"]},
    {"id": "c", "kind": "wasi-component", "paths": ["c/**"], "wit": ["wit/c/"], "imports": ["b"]}
  ]
}"#;

struct Fixture {
    root: PathBuf,
}

impl Fixture {
    /// A tree with three modules: a <- b <- c (c imports b, b imports a).
    fn new(name: &str) -> Fixture {
        let root = std::env::temp_dir().join(format!("wa-engine-test-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        for (path, body) in [
            ("a/src/lib.rs", "pub fn a() -> u32 { 1 }\n"),
            ("b/src/lib.rs", "pub fn b() -> u32 { wa_engine_fixture_a::a() }\n"),
            ("c/src/lib.rs", "pub fn c() -> u32 { 3 }\n"),
            ("wit/a/a.wit", "world a {\n  // the first module\n  export run: func() -> u32;\n}\n"),
            ("wit/b/b.wit", "world b {\n  import a;\n  export run: func() -> u32;\n}\n"),
            ("wit/c/c.wit", "world c {\n  import b;\n  export run: func() -> u32;\n}\n"),
        ] {
            let full = root.join(path);
            fs::create_dir_all(full.parent().unwrap()).unwrap();
            fs::write(full, body).unwrap();
        }
        fs::write(root.join("factory-module-map.json"), MAP_JSON).unwrap();
        let map = root.join("factory");
        fs::create_dir_all(&map).unwrap();
        fs::write(map.join("module-map.json"), MAP_JSON).unwrap();
        Fixture { root }
    }

    fn map(&self) -> Map {
        Map::load(&self.root.join("factory/module-map.json")).unwrap()
    }

    /// The tree's file list, without git: the digest functions take the list, so a fixture needs no repository.
    fn tracked(&self) -> Vec<String> {
        let mut files = Vec::new();
        fn walk(root: &Path, at: &Path, out: &mut Vec<String>) {
            for entry in fs::read_dir(at).unwrap() {
                let entry = entry.unwrap();
                let path = entry.path();
                if path.is_dir() {
                    walk(root, &path, out);
                } else {
                    out.push(path.strip_prefix(root).unwrap().to_string_lossy().replace('\\', "/"));
                }
            }
        }
        walk(&self.root, &self.root, &mut files);
        files.sort();
        files
    }

    fn digests(&self) -> Vec<Digests> {
        digests(&self.root, &self.map(), &self.tracked(), "rustc-test").unwrap()
    }

    fn write(&self, path: &str, body: &str) {
        let full = self.root.join(path);
        fs::create_dir_all(full.parent().unwrap()).unwrap();
        fs::write(full, body).unwrap();
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn find(all: &[Digests], id: &str) -> Digests {
    all.iter().find(|digests| digests.id == id).unwrap().clone()
}

#[test]
fn a_digest_is_a_function_of_bytes_and_not_of_a_directory() {
    let one = Fixture::new("same-one");
    let two = Fixture::new("same-two");
    let left = one.digests();
    let right = two.digests();
    assert_eq!(left, right, "the same content in two directories is the same digests");
    // ...and the proof key of a dependent covers what it imports, so it is not the same as its own impl.
    assert_ne!(find(&left, "b").proof_key, find(&left, "b").impl_digest);
}

#[test]
fn a_break_inside_one_module_moves_only_that_module() {
    let fixture = Fixture::new("impl-break");
    let before = fixture.digests();
    fixture.write("a/src/lib.rs", "pub fn a() -> u32 { 2 }\n");
    let after = fixture.digests();
    let plan = plan(&before, &after);
    assert_eq!(plan.prove.len(), 1, "exactly one module to prove: {plan:?}");
    assert_eq!(plan.prove[0].id, "a");
    assert_eq!(plan.prove[0].why, "impl");
    // an impl change in a does not move a dependent's proof key: b does not re-prove for a's body.
    assert_eq!(find(&before, "b").proof_key, find(&after, "b").proof_key);
    assert_eq!(find(&before, "c").proof_key, find(&after, "c").proof_key);
}

#[test]
fn a_break_of_the_interface_moves_it_and_its_direct_dependents_and_nothing_else() {
    let fixture = Fixture::new("interface-break");
    let before = fixture.digests();
    fixture.write("wit/a/a.wit", "world a {\n  // the first module\n  export run: func() -> u32;\n  export stop: func();\n}\n");
    let after = fixture.digests();
    let plan = plan(&before, &after);
    let ids: Vec<&str> = plan.prove.iter().map(|entry| entry.id.as_str()).collect();
    assert_eq!(ids, vec!["a", "b"], "a's interface and its direct dependent b, never c: {plan:?}");
    assert_eq!(plan.prove[0].why, "interface");
    assert_eq!(plan.prove[1].why, "import");
    assert_eq!(find(&before, "c").proof_key, find(&after, "c").proof_key, "a second-order dependent does not move");
}

#[test]
fn a_comment_is_not_an_interface_change() {
    let fixture = Fixture::new("comment");
    let before = fixture.digests();
    fixture.write("wit/a/a.wit", "world a {\n  // a longer comment, saying more\n  /* and a block\n     over lines */\n  export run: func() -> u32;\n}\n");
    let after = fixture.digests();
    assert_eq!(find(&before, "a").interface, find(&after, "a").interface);
    let plan = plan(&before, &after);
    assert!(plan.prove.is_empty(), "a comment is not the interface: {plan:?}");
}

#[test]
fn asking_twice_is_nothing_to_prove_and_costs_under_a_second() {
    let fixture = Fixture::new("twice");
    let before = fixture.digests();
    let started = Instant::now();
    let after = fixture.digests();
    let plan = plan(&before, &after);
    let spent = started.elapsed();
    assert!(plan.prove.is_empty(), "the same tree is nothing to prove: {plan:?}");
    assert_eq!(plan.unchanged, 3);
    assert!(spent.as_millis() < 1000, "asking twice took {spent:?}, and the brief allows <= 1 s");
}

#[test]
fn the_store_is_content_addressed_and_refuses_a_second_different_body() {
    let fixture = Fixture::new("store");
    let store = Store::at(fixture.root.join("store"));
    assert!(!store.has("proofs", "abc123"));
    assert!(store.put("proofs", "abc123", b"{\"verdict\":\"green\"}").unwrap(), "the first put writes");
    assert!(!store.put("proofs", "abc123", b"{\"verdict\":\"green\"}").unwrap(), "the same bytes are already there");
    assert_eq!(store.get("proofs", "abc123").unwrap().unwrap(), b"{\"verdict\":\"green\"}".to_vec());
    let clash = store.put("proofs", "abc123", b"{\"verdict\":\"red\"}");
    assert!(clash.is_err(), "one key cannot hold two bodies: {clash:?}");
    // the key is the digest, so a store never learned which tree wrote it
    assert!(store.has("proofs", "abc123"));
    assert!(!store.has("proofs", "wrong"));
}

#[test]
fn the_patterns_mean_what_the_map_means() {
    assert!(pattern_matches("a/**", "a/src/lib.rs"));
    assert!(pattern_matches("a/**", "a/x"));
    assert!(!pattern_matches("a/**", "ab/x"));
    assert!(pattern_matches("wit/a/", "wit/a/a.wit"));
    assert!(pattern_matches("*.md", "README.md"));
    assert!(!pattern_matches("*.md", "docs/README.md"));
    assert!(pattern_matches("lua/core/**", "lua/core/chat.lua"));
    assert!(!pattern_matches("lua/core/**", "lua/core"));
}

#[test]
fn a_module_with_no_world_has_no_interface_and_that_is_not_an_empty_digest() {
    let fixture = Fixture::new("no-world");
    let mut map = fixture.map();
    for module in &mut map.modules {
        module.wit.clear();
    }
    let tracked = fixture.tracked();
    assert_eq!(interface_digest(&fixture.root, &map, "a", &tracked).unwrap(), None);
    let all: BTreeMap<String, Option<String>> = map.modules.iter().map(|module| (module.id.clone(), None)).collect();
    let digests = digests_for(&fixture.root, &map, "b", &tracked, "rustc-test", &all).unwrap();
    assert_eq!(digests.interface, None);
    assert!(!digests.proof_key.is_empty());
}

// A MODULE OWN TESTS ARE PART OF WHAT MOVED. Measured 08/12: prove already folds the tests digest into the key it
// caches under, so a changed fixture re-ran - but the plan compared proof keys only, and a fixture-only change
// planned NOTHING, which would leave a landing that fixed a test covered by no module.
#[test]
fn fixture_move_plans_its_module() {
    use wa_engine::{plan, Digests};
    let module = |proof_key: &str, tests: Option<&str>| Digests {
        id: "tz".into(),
        impl_digest: "a".repeat(64),
        interface: Some("b".repeat(64)),
        proof_key: proof_key.into(),
        tests: tests.map(|value| value.to_string()),
        files: 1,
        bytes: 10,
    };
    let before = vec![module(&"c".repeat(64), Some(&"d".repeat(64)))];
    let after = vec![module(&"c".repeat(64), Some(&"e".repeat(64)))];
    let planned = plan(&before, &after);
    assert_eq!(planned.prove.len(), 1, "a fixture-only move must plan the module");
    assert_eq!(planned.prove[0].why, "tests", "and it must say why");
    let same = vec![module(&"c".repeat(64), Some(&"d".repeat(64)))];
    assert_eq!(plan(&before, &same).prove.len(), 0, "nothing moved, nothing planned");
}
