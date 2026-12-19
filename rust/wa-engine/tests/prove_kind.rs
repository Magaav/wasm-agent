//! THE KIND DISPATCH (plan section 20, step (a)).
//!
//! A module whose manifest says `service` cannot be proved on the tool path: `components::mcp` runs a component as a WASI
//! Command, its linker carries WASI alone, and a service is a kernel-driven loop (queue, bus, http). Before this, the
//! refusal came from the linker - `wa:queue/worker@0.1.0: a matching implementation was not found in the linker` - which
//! names an import and leaves the reader to guess which grant to add. The judge here is that the refusal names ITSELF and
//! the module, before any component is loaded; the tool path stays exactly as it was, which the second case pins.
use std::path::{Path, PathBuf};
use wa_engine::{prove::prove, Map, Store};

fn repo() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf()
}

fn store() -> Store {
    // A store of its own, so this row never writes into the node's: the refusal happens before any record is written.
    let root = std::env::temp_dir().join("wa-engine-prove-kind");
    let _ = std::fs::remove_dir_all(&root);
    Store::at(root)
}

#[test]
fn a_service_module_is_refused_by_name_and_not_by_the_linker() {
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).expect("the map");
    let error = prove(&root, &map, "wa-whatsapp", "unattested", &store(), false)
        .expect_err("a service module must not be proved on the tool path");
    let text = format!("{error:#}");
    assert!(text.contains("service_not_yet_supported"), "the refusal names itself: {text}");
    assert!(text.contains("wa-whatsapp"), "and names the module: {text}");
    assert!(
        !text.contains("a matching implementation was not found"),
        "it must NOT be the linker's message any more: {text}"
    );
}

#[test]
fn a_tool_module_without_fixtures_says_so_by_name() {
    let root = repo();
    let map = Map::load(&root.join("factory/module-map.json")).expect("the map");
    let error = prove(&root, &map, "codemode", "unattested", &store(), false)
        .expect_err("a tool with no fixtures has nothing to prove");
    let text = format!("{error:#}");
    assert!(text.contains("declares no fixtures"), "the refusal names the gap: {text}");
    assert!(!text.contains("service_not_yet_supported"), "a tool is not a service: {text}");
}
