//! THE REGISTRY STAYS TRUE (mission every-block-follows-the-width, Victor 23/11).
//!
//! `rust/wa-term/src/blocks.rs` is the one list of transcript block kinds, and three things can go
//! wrong with a list like that: a kind is added and the fixture the pty row drives is never told, a
//! marker is emitted by something in `lua/` and no kind owns it, or the one kind that must NOT follow
//! the width starts being emitted. Each of those is a check here, and each names the file it read.
//!
//! The rows these checks read are the tree's own sources, so this test runs from the crate's directory
//! (cargo does that): `CARGO_MANIFEST_DIR` is `rust/wa-term`, and the repository root is two levels up.
use std::path::{Path, PathBuf};

use wa_term::blocks::{self, Kind};

fn repo() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("..").join("..").canonicalize().expect("the repository root")
}

fn sources(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() { sources(&path, out); }
        else if path.extension().is_some_and(|ext| ext == "lua") { out.push(path); }
    }
}

fn lua_files() -> Vec<PathBuf> {
    let mut files = Vec::new();
    sources(&repo().join("lua"), &mut files);
    assert!(!files.is_empty(), "the tree has Lua sources to read");
    files
}

#[test]
fn every_marker_a_lua_file_emits_belongs_to_a_registered_kind() {
    // A marker is the protocol's `\1<letter>`: one byte and a letter, written in Lua source as the two
    // characters `\1` and the letter. A letter nobody registered is a block kind that exists and cannot
    // be drawn, classified or measured - which is exactly the kind of thing that used to be found only
    // by a reader noticing a row that stayed at the old width.
    let registered: Vec<String> = blocks::KINDS.iter()
        .map(|entry| entry.marker.replace('\u{1}', "\\1"))
        .filter(|marker| marker.starts_with("\\1"))
        .collect();
    assert!(registered.iter().any(|marker| marker == "\\1r\\1"), "the rule marker is registered");
    let mut unknown: Vec<String> = Vec::new();
    for path in lua_files() {
        let text = std::fs::read_to_string(&path).expect("a Lua source reads");
        let bytes = text.as_bytes();
        for index in 0..bytes.len().saturating_sub(2) {
            if bytes[index] != b'\\' || bytes[index + 1] != b'1' { continue }
            let letter = bytes[index + 2];
            if !letter.is_ascii_alphabetic() { continue }
            let marker = format!("\\1{}", letter as char);
            if registered.iter().any(|known| known.starts_with(&marker)) { continue }
            unknown.push(format!("{}: {marker}", path.strip_prefix(repo()).unwrap_or(&path).display()));
        }
    }
    unknown.sort();
    unknown.dedup();
    assert!(unknown.is_empty(),
        "a marker no kind in rust/wa-term/src/blocks.rs owns was found in the Lua sources: {unknown:?}");
}

#[test]
fn nothing_emits_the_one_kind_that_does_not_reflow() {
    // `Preformatted` exists so that handing over finished rows is a decision made BY NAME. The moment
    // something in `lua/` starts emitting its marker, a block stops following the width - silently,
    // because the host would draw it correctly at the width it was written at. So the marker must not
    // appear in a Lua file at all, and the next mission that wants one has to say so in blocks.rs.
    let marker = blocks::registered(Kind::Preformatted).marker;
    assert_eq!(marker, "\u{1}f\u{1}", "the preformatted marker is the protocol's");
    let escape = marker.replace('\u{1}', "\\1");
    let mut found: Vec<String> = Vec::new();
    for path in lua_files() {
        let text = std::fs::read_to_string(&path).expect("a Lua source reads");
        if text.contains(&escape) { found.push(path.strip_prefix(repo()).unwrap_or(&path).display().to_string()); }
    }
    assert!(found.is_empty(), "{found:?} emit the preformatted marker; nothing may (rust/wa-term/src/blocks.rs)");
}

#[test]
fn the_pty_rows_kind_list_is_the_registry() {
    // `scripts/fixtures/block-kinds.json` is what `scripts/test-block-resize-pty.mjs` drives, and this
    // is what keeps it from drifting from the registry: same kinds, in the same order, and the one kind
    // that must not be produced says so (`"producer": null`). A new kind is therefore in the pty row's
    // check the moment it is in the registry, without anyone remembering to add it to a list.
    let path = repo().join("scripts/fixtures/block-kinds.json");
    let text = std::fs::read_to_string(&path).expect("scripts/fixtures/block-kinds.json reads");
    let names: Vec<&str> = blocks::KINDS.iter().map(|entry| entry.name).collect();
    let mut seen: Vec<String> = Vec::new();
    for entry in text.split('{').skip(1) {
        let Some(name) = entry.split("\"name\": \"").nth(1) else { continue };
        let Some(name) = name.split('"').next() else { continue };
        let producer = entry.split("\"producer\": ").nth(1).and_then(|rest| rest.split([',', '}']).next());
        let Some(producer) = producer else { continue };
        let producer = producer.trim();
        if producer == "null" {
            assert_eq!(name, "preformatted",
                "only the preformatted kind may be one nothing produces ({name} says it is not produced)");
        }
        // A kind the pty row drives needs a producer and a sentence saying how it is put on screen:
        // a fixture that cannot say what it draws cannot measure anything.
        let how = entry.split("\"how\": \"").nth(1).and_then(|rest| rest.split('"').next()).unwrap_or_default();
        assert!(!how.is_empty(), "{name} says how it is put on screen");
        seen.push(name.to_string());
    }
    assert_eq!(seen, names,
        "the pty row's kinds are the registry's, in the registry's order (blocks.rs {names:?}, fixture {seen:?})");
    assert_eq!(blocks::KINDS.len(), names.len(), "and there is one entry per kind");
}
