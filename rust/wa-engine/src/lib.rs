//! The proof engine's core: digests of INPUTS, a plan from two trees, a content-addressed store.
//!
//! WHY IT IS KEYED BY BYTES AND NOT BY PATHS. Measured 07/12 on the old path: every change arrives in a fresh
//! worktree, so a cache keyed by "the tree a build happened in" was a guaranteed miss - a two-file script change
//! paid 211 s of host build and ~140 s of component builds inside a 476 s proof. Nothing here reads a branch, a
//! worktree name or a timestamp: one module's digest is a function of its files and its compiler, so the same
//! module on any node, in any directory, is one key.
//!
//! WHAT A DIGEST COVERS, AND WHAT IT DOES NOT.
//! * `impl` covers every tracked file under the module's patterns (path and content) plus the toolchain identity the
//!   caller passes. It does not cover the compiler's own version implicitly: pass it, or the digest claims less than
//!   the bytes do (docs/COMPONENTS.md, "the compiler is an input": one source, two rustc versions, two artifacts).
//! * `interface` covers the module's WIT with comments stripped and blank lines removed, so a comment is not an
//!   interface change - which is the whole point of calling it normalised.
//! * `proof_key` is what a proof is stored under: impl + interface + the interface digests of the modules this one
//!   imports. A dependency whose IMPL changed does not move a dependent's proof key; only an interface change does,
//!   and that is exactly the "re-prove the direct dependents, and nothing else" rule the brief asks for.
pub mod lock;
pub mod verify;
pub mod release;
pub mod publish;
pub mod prove;

use serde::{Deserialize, Serialize};
use sha2::{Digest as _, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

// ---------------------------------------------------------------------------------------------------------------
// the map: the one owner of "which module owns which path" (scripts/check-module-map.mjs refuses an orphan path)
// ---------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct Module {
    pub id: String,
    pub kind: String,
    #[serde(default)]
    pub paths: Vec<String>,
    #[serde(default)]
    pub wit: Vec<String>,
    #[serde(default)]
    pub imports: Vec<String>,
    /// What PROVES this module (its fixtures, a row set). A separate claim from path ownership: fixtures/ has
    /// one owner in the partition, while fixtures/outbox/ is what proves outbox.
    #[serde(default)]
    pub tests: Vec<String>,
    #[serde(default)]
    pub boundary: Option<String>,
    #[serde(default)]
    pub note: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct Map {
    pub version: u32,
    #[serde(default)]
    pub note: Option<String>,
    pub modules: Vec<Module>,
}

impl Map {
    pub fn load(path: &Path) -> Result<Map, Error> {
        let text = fs::read_to_string(path).map_err(|error| Error::Io(path.to_path_buf(), error))?;
        let map: Map = serde_json::from_str(&text)
            .map_err(|error| Error::Bad(format!("{} is not a module map: {error}", path.display())))?;
        if map.version != 1 {
            return Err(Error::Bad(format!("map version {} is not 1", map.version)));
        }
        let mut seen = BTreeSet::new();
        for module in &map.modules {
            if !seen.insert(module.id.clone()) {
                return Err(Error::Bad(format!("module {} is declared twice", module.id)));
            }
        }
        Ok(map)
    }

    pub fn get(&self, id: &str) -> Option<&Module> {
        self.modules.iter().find(|module| module.id == id)
    }

    /// Direct dependents: the modules that import `id`. The engine never guesses beyond this, because a
    /// second-order dependent's proof key does not move when `id`'s impl changes (see the module doc).
    pub fn dependents_of(&self, id: &str) -> Vec<String> {
        self.modules
            .iter()
            .filter(|module| module.imports.iter().any(|dep| dep == id))
            .map(|module| module.id.clone())
            .collect()
    }
}

// ---------------------------------------------------------------------------------------------------------------
// patterns: the same semantics as scripts/check-module-map.mjs, so the two cannot disagree about one path
// ---------------------------------------------------------------------------------------------------------------

/// `dir/**` is every path under `dir`; a trailing `/` is a directory too (`wit/world/`); `*` matches inside one
/// segment; anything else is an exact path. Kept small on purpose: a glob dialect with two implementations drifts.
pub fn pattern_matches(pattern: &str, path: &str) -> bool {
    let body = if pattern.ends_with('/') { format!("{pattern}**") } else { pattern.to_string() };
    let pattern_parts: Vec<&str> = body.split('/').collect();
    let path_parts: Vec<&str> = path.split('/').collect();
    fn walk(pat: &[&str], seg: &[&str]) -> bool {
        match (pat.first(), seg.first()) {
            (None, None) => true,
            (Some(&"**"), _) => {
                // '**' at the end swallows the rest - but the SEPARATOR is part of the pattern, so 'lua/core/**'
                // matches 'lua/core/chat.lua' and not the directory 'lua/core' itself. scripts/check-module-map.mjs
                // compiles the same pattern to ^lua/core/.*$; the two must agree about one path or the map and the
                // engine would disagree about who owns it.
                if pat.len() == 1 {
                    !seg.is_empty()
                } else {
                    (0..=seg.len()).any(|skip| walk(&pat[1..], &seg[skip..]))
                }
            }
            (Some(_), None) => false,
            (None, Some(_)) => false,
            (Some(p), Some(s)) => segment_matches(p, s) && walk(&pat[1..], &seg[1..]),
        }
    }
    fn segment_matches(pattern: &str, text: &str) -> bool {
        match pattern.find('*') {
            None => pattern == text,
            Some(at) => {
                let (head, tail) = (&pattern[..at], &pattern[at + 1..]);
                if !text.starts_with(head) {
                    return false;
                }
                let rest = &text[head.len()..];
                if tail.is_empty() {
                    return true; // a trailing star takes the rest of the segment
                }
                // every place the star could stop, so a second star still gets its chance
                (0..=rest.len())
                    .filter(|skip| rest.is_char_boundary(*skip))
                    .any(|skip| segment_matches(tail, &rest[skip..]))
            }
        }
    }
    walk(&pattern_parts, &path_parts)
}


/// The same semantics as `pattern_matches`, for the hot path: a trailing `/**` and a trailing `/` are prefix tests,
/// which is what nearly every pattern in the map is. Falling back to the full matcher keeps ONE semantics; this is only
/// a cheaper route to it.
pub fn pattern_matches_fast(pattern: &str, path: &str) -> bool {
    if let Some(prefix) = pattern.strip_suffix("/**") {
        return path.len() > prefix.len()
            && path.starts_with(prefix)
            && path.as_bytes().get(prefix.len()) == Some(&b'/');
    }
    if let Some(prefix) = pattern.strip_suffix('/') {
        return path.len() > prefix.len()
            && path.starts_with(prefix)
            && path.as_bytes().get(prefix.len()) == Some(&b'/');
    }
    if !pattern.contains('*') {
        return pattern == path;
    }
    pattern_matches(pattern, path)
}

// ---------------------------------------------------------------------------------------------------------------
// digests
// ---------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Digests {
    pub id: String,
    pub impl_digest: String,
    pub interface: Option<String>,
    pub proof_key: String,
    /// THE MODULE OWN TESTS, digested. prove already folds this into the key it caches under (prove.rs: the
    /// proof key plus the tests digest), so the store re-runs a module whose fixture changed - but the PLAN
    /// compared proof keys without it, and measured 08/12: a change to a module fixture planned NOTHING, so a
    /// landing that only fixed a test would have been covered by no module at all.
    pub tests: Option<String>,
    pub files: usize,
    pub bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Why {
    pub id: String,
    /// "impl" | "interface" | "import:<module>" | "new"
    pub why: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct Plan {
    pub prove: Vec<Why>,
    pub unchanged: usize,
    pub modules: usize,
}

fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

pub fn digest_of(bytes: &[u8]) -> String { sha256(bytes) }

fn sha256(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    hex(&hasher.finalize())
}

/// Every tracked path a module owns, sorted. `tracked` is the tree's own list (git ls-files), so a file that git
/// does not carry never reaches a digest - the same list scripts/check-module-map.mjs assigns.
/// What one tracked path contributes to a digest.
pub enum Entry {
    File(Vec<u8>),
    Link(String),
}

pub fn read_entry(root: &Path, path: &str) -> Result<Entry, Error> {
    let full = root.join(path);
    let meta = fs::symlink_metadata(&full).map_err(|error| Error::Io(full.clone(), error))?;
    let kind = meta.file_type();
    if kind.is_symlink() {
        let target = fs::read_link(&full).map_err(|error| Error::Io(full, error))?;
        return Ok(Entry::Link(target.to_string_lossy().into_owned()));
    }
    if kind.is_file() {
        return Ok(Entry::File(fs::read(&full).map_err(|error| Error::Io(full, error))?));
    }
    Err(Error::Bad(format!(
        "{} is a tracked path that is not a file (a directory or a gitlink): the engine refuses to digest it silently",
        full.display()
    )))
}

pub fn module_files(map: &Map, id: &str, tracked: &[String]) -> Vec<String> {
    let module = match map.get(id) {
        Some(module) => module,
        None => return Vec::new(),
    };
    // paths only: the world is the INTERFACE, and an interface change must not read as an impl change
    let patterns: Vec<&str> = module.paths.iter().map(|pattern| pattern.as_str()).collect();
    let mut files: Vec<String> = tracked
        .iter()
        .filter(|path| patterns.iter().any(|pattern| pattern_matches_fast(pattern, path)))
        .cloned()
        .collect();
    files.sort();
    files
}

/// A module's impl digest: `sha256(impl-v1 \0 toolchain \0 (path \0 sha256(content) \n)*)`.
/// The header word is part of the key so a future change to what is covered cannot be mistaken for the same digest.
pub fn impl_digest(root: &Path, map: &Map, id: &str, tracked: &[String], toolchain: &str) -> Result<(String, usize, u64), Error> {
    let files = module_files(map, id, tracked);
    let mut hasher = Sha256::new();
    hasher.update(b"wa-impl-v1\0");
    hasher.update(toolchain.as_bytes());
    hasher.update(b"\0");
    let mut bytes = 0u64;
    for path in &files {
        match read_entry(root, path)? {
            Entry::File(content) => {
                bytes += content.len() as u64;
                hasher.update(path.as_bytes());
                hasher.update(b"\0file\0");
                hasher.update(sha256(&content).as_bytes());
            }
            Entry::Link(target) => {
                hasher.update(path.as_bytes());
                hasher.update(b"\0link\0");
                hasher.update(target.as_bytes());
            }
        }
        hasher.update(b"\n");
    }
    Ok((hex(&hasher.finalize()), files.len(), bytes))
}

/// Normalised WIT: comments stripped, blank lines dropped, each line trimmed, declarations in file order.
/// File ORDER is part of the digest (a world's files are named), but the comment text is not: a comment is not
/// something a dependent can observe.
pub fn normalise_wit(text: &str) -> String {
    let mut out: Vec<String> = Vec::new();
    let mut in_block = false;
    for raw in text.lines() {
        let mut rest: &str = raw.trim();
        let mut kept = String::new();
        // The two comment forms WIT has. A block comment can open and close on different lines, which is why the
        // state lives outside the loop.
        while !rest.is_empty() {
            if in_block {
                match rest.find("*/") {
                    Some(at) => {
                        rest = rest[at + 2..].trim_start();
                        in_block = false;
                    }
                    None => rest = "",
                }
                continue;
            }
            match rest.find("//") {
                Some(at) => {
                    kept.push_str(&rest[..at]);
                    rest = "";
                }
                None => match rest.find("/*") {
                    Some(at) => {
                        kept.push_str(&rest[..at]);
                        rest = &rest[at + 2..];
                        in_block = true;
                    }
                    None => {
                        kept.push_str(rest);
                        rest = "";
                    }
                },
            }
        }
        let line = kept.trim();
        if !line.is_empty() {
            // Whitespace inside a line is not the interface either: one space, one line, one condition.
            out.push(line.split_whitespace().collect::<Vec<_>>().join(" "));
        }
    }
    out.join("\n")
}

/// A module's interface digest over its worlds, or `None` when it has none (a shell or docs module has no interface,
/// and "no interface" is a fact, not an empty digest that could collide with a digest of nothing).
pub fn interface_digest(root: &Path, map: &Map, id: &str, tracked: &[String]) -> Result<Option<String>, Error> {
    let module = match map.get(id) {
        Some(module) => module,
        None => return Ok(None),
    };
    if module.wit.is_empty() {
        return Ok(None);
    }
    let mut files: Vec<String> = tracked
        .iter()
        .filter(|path| module.wit.iter().any(|pattern| pattern_matches_fast(pattern, path)))
        .cloned()
        .collect();
    if files.is_empty() {
        return Ok(None);
    }
    files.sort();
    let mut hasher = Sha256::new();
    hasher.update(b"wa-interface-v1\0");
    for path in &files {
        // A world is made of regular files; a symlink to another world (wit/*/deps/*) is not this world's text, and
        // its content is counted where it lives, so it contributes its target and nothing else.
        match read_entry(root, path)? {
            Entry::File(content) => {
                let text = String::from_utf8_lossy(&content);
                hasher.update(path.as_bytes());
                hasher.update(b"\0");
                hasher.update(normalise_wit(&text).as_bytes());
            }
            Entry::Link(target) => {
                hasher.update(path.as_bytes());
                hasher.update(b"\0link\0");
                hasher.update(target.as_bytes());
            }
        }
        hasher.update(b"\n");
    }
    Ok(Some(hex(&hasher.finalize())))
}

/// One module's three digests. `interfaces` is every module's interface digest, because the proof key needs its
/// imports' - so a caller digests the whole map once and asks for keys afterwards.
pub fn digests_for(
    root: &Path,
    map: &Map,
    id: &str,
    tracked: &[String],
    toolchain: &str,
    interfaces: &BTreeMap<String, Option<String>>,
) -> Result<Digests, Error> {
    let (impl_digest, files, bytes) = impl_digest(root, map, id, tracked, toolchain)?;
    let interface = interface_digest(root, map, id, tracked)?;
    let proof_key = proof_key_of(map, id, &impl_digest, interface.as_ref(), interfaces);
    let tests = tests_digest(root, map, id, tracked)?;
    Ok(Digests { id: id.to_string(), impl_digest, interface, proof_key, tests, files, bytes })
}

/// Every module's digests for one tree. Two passes on purpose: interfaces first (a proof key needs its imports').
pub fn digests(root: &Path, map: &Map, tracked: &[String], toolchain: &str) -> Result<Vec<Digests>, Error> {
    let mut interfaces: BTreeMap<String, Option<String>> = BTreeMap::new();
    for module in &map.modules {
        interfaces.insert(module.id.clone(), interface_digest(root, map, &module.id, tracked)?);
    }
    let mut out = Vec::with_capacity(map.modules.len());
    for module in &map.modules {
        out.push(digests_for(root, map, &module.id, tracked, toolchain, &interfaces)?);
    }
    out.sort_by(|a, b| a.id.cmp(&b.id));
    Ok(out)
}

/// The digest of a module OWN TESTS: the fixture files its `tests` patterns name, in tracked order, by object id.
/// It answers None for a module that declares none, which is a different fact from a digest and is reported as one.
pub fn tests_digest(root: &Path, map: &Map, id: &str, tracked: &[String]) -> Result<Option<String>, Error> {
    let Some(module) = map.get(id) else { return Ok(None) };
    if module.tests.is_empty() { return Ok(None) };
    let mut names: Vec<String> = Vec::new();

    for pattern in &module.tests {
        for path in tracked {
            if pattern_matches_fast(pattern, path) { names.push(path.clone()); }
        }
    }
    names.sort();
    names.dedup();
    if names.is_empty() { return Ok(None) };
    let mut hasher = Sha256::new();
    hasher.update(b"wa-tests-v1\0");
    for name in &names {
        match read_entry(root, name)? {
            Entry::File(content) => { hasher.update(name.as_bytes()); hasher.update(b"\0file\0"); hasher.update(sha256(&content).as_bytes()); }
            Entry::Link(target) => { hasher.update(name.as_bytes()); hasher.update(b"\0link\0"); hasher.update(target.as_bytes()); }
        }
        hasher.update(b"\n");
    }
    Ok(Some(hex(&hasher.finalize())))
}
/// The plan: the modules whose proof key moved between two trees, each with the reason it moved. A module absent
/// from the base is `new`; an impl move is `impl`; an interface move is `interface`; and a module whose own bytes
/// did not move but whose key did is an `import:<dep>` case - exactly the direct dependents, never more.
pub fn plan(base: &[Digests], tree: &[Digests]) -> Plan {
    let at: BTreeMap<&str, &Digests> = base.iter().map(|digests| (digests.id.as_str(), digests)).collect();
    let mut prove = Vec::new();
    for now in tree {
        match at.get(now.id.as_str()) {
            None => prove.push(Why { id: now.id.clone(), why: "new".into() }),
            Some(before) => {
                // A TESTS-ONLY MOVE IS STILL A MOVE. The first version of this fix put the tests comparison in the
                // chain of reasons BELOW this guard, and the guard answered first: measured 08/12, a fixture-only
                // change still planned nothing because the two proof keys it compared were equal. The guard is
                // where the two keys belong together.
                if before.proof_key == now.proof_key && before.tests == now.tests {
                    continue;
                }
                let why = if before.impl_digest != now.impl_digest {
                    "impl"
                } else if before.interface != now.interface {
                    "interface"
                } else if before.tests != now.tests {
                    // THE MODULE TESTS MOVED: the promise is the same, the evidence for it is not, and prove will
                    // re-run because its cache key folds the tests in. Named for what it is rather than as an import.
                    "tests"
                } else {
                    "import"
                };
                prove.push(Why { id: now.id.clone(), why: why.into() });
            }
        }
    }
    let modules = tree.len();
    let unchanged = modules.saturating_sub(prove.len());
    Plan { prove, unchanged, modules }
}

// ---------------------------------------------------------------------------------------------------------------
// the store: content addressed, one directory, never keyed by a tree or a branch
// ---------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Store {
    root: PathBuf,
}

impl Store {
    pub fn at(root: impl Into<PathBuf>) -> Store {
        Store { root: root.into() }
    }

    fn path_for(&self, kind: &str, key: &str) -> PathBuf {
        // Two characters of fan-out: one directory with 100 000 entries is a listing every reader pays for.
        let (prefix, rest) = key.split_at(2.min(key.len()));
        self.root.join(kind).join(prefix).join(rest)
    }

    /// Replace a record whose bytes a DIFFERENT prover wrote. A proof is meaningful only for the engine that
    /// made it, so a record under the same proof key from another prover is stale, not a conflict.
    pub fn put_over(&self, kind: &str, key: &str, bytes: &[u8]) -> Result<bool, Error> {
        let path = self.path_for(kind, key);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|error| Error::Io(parent.to_path_buf(), error))?;
        }
        let temp = path.with_extension("tmp");
        fs::write(&temp, bytes).map_err(|error| Error::Io(temp.clone(), error))?;
        fs::rename(&temp, &path).map_err(|error| Error::Io(path.clone(), error))?;
        Ok(true)
    }
    /// Where a key lives, for a caller that wants to name the file it read or wrote.
    pub fn path_for_reading(&self, kind: &str, key: &str) -> PathBuf { self.path_for(kind, key) }

    pub fn has(&self, kind: &str, key: &str) -> bool {
        self.path_for(kind, key).exists()
    }

    pub fn get(&self, kind: &str, key: &str) -> Result<Option<Vec<u8>>, Error> {
        let path = self.path_for(kind, key);
        match fs::read(&path) {
            Ok(bytes) => Ok(Some(bytes)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(Error::Io(path, error)),
        }
    }

    /// A write that is atomic and never overwrites a different body: a digest that already holds other bytes is a
    /// defect in the caller (or a hash collision), and it is refused by name rather than silently replaced.
    pub fn put(&self, kind: &str, key: &str, bytes: &[u8]) -> Result<bool, Error> {
        let path = self.path_for(kind, key);
        if let Some(existing) = self.get(kind, key)? {
            if existing == bytes {
                return Ok(false);
            }
            return Err(Error::Bad(format!("{} already holds different bytes", path.display())));
        }
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|error| Error::Io(parent.to_path_buf(), error))?;
        }
        let temp = path.with_extension("tmp");
        fs::write(&temp, bytes).map_err(|error| Error::Io(temp.clone(), error))?;
        fs::rename(&temp, &path).map_err(|error| Error::Io(path.clone(), error))?;
        Ok(true)
    }
}

// ---------------------------------------------------------------------------------------------------------------

#[derive(Debug)]
pub enum Error {
    Io(PathBuf, io::Error),
    Bad(String),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Io(path, error) => write!(f, "{}: {error}", path.display()),
            Error::Bad(why) => f.write_str(why),
        }
    }
}

impl std::error::Error for Error {}

/// The tree's own file list, from git: the engine assigns no path git does not carry, so a scratch build output can
/// never enter a digest.
pub fn tracked_files(root: &Path) -> Result<Vec<String>, Error> {
    let output = std::process::Command::new("git")
        .arg("-C")
        .arg(root)
        .args(["ls-files", "-z"])
        .output()
        .map_err(|error| Error::Io(root.to_path_buf(), error))?;
    if !output.status.success() {
        return Err(Error::Bad(format!("{} is not a git tree (git ls-files failed)", root.display())));
    }
    let text = String::from_utf8_lossy(&output.stdout);
    Ok(text.split('\0').filter(|path| !path.is_empty()).map(|path| path.to_string()).collect())
}

/// The proof key formula, in ONE place: impl + interface + the interface digests of what the module imports.
/// Both digest modes (content, and git's object ids) call this, so the two cannot drift into different keys for the
/// same module.
pub fn proof_key_of(
    map: &Map,
    id: &str,
    impl_digest: &str,
    interface: Option<&String>,
    interfaces: &BTreeMap<String, Option<String>>,
) -> String {
    let mut imports: Vec<&String> = Vec::new();
    if let Some(module) = map.get(id) {
        for dep in &module.imports {
            imports.push(dep);
        }
    }
    imports.sort();
    let mut hasher = Sha256::new();
    hasher.update(b"wa-proof-key-v1\0");
    hasher.update(impl_digest.as_bytes());
    hasher.update(b"\0");
    hasher.update(interface.cloned().unwrap_or_else(|| "-".into()).as_bytes());
    hasher.update(b"\0");
    for dep in imports {
        let dep_interface = interfaces.get(dep).cloned().flatten().unwrap_or_else(|| "-".into());
        hasher.update(dep.as_bytes());
        hasher.update(b"=");
        hasher.update(dep_interface.as_bytes());
        hasher.update(b"\n");
    }
    hex(&hasher.finalize())
}

/// One module's digests from git's object ids: impl over the ids, interface and proof key as always.
/// The interface digest still reads the module's worlds from the tree, which is why a commit digest is only offered for
/// the tree that is checked out (a named limit, not a guess: see the CLI).
pub fn digests_for_inputs(
    root: &Path,
    map: &Map,
    id: &str,
    tracked: &[String],
    toolchain: &str,
    interfaces: &BTreeMap<String, Option<String>>,
    inputs: &Inputs,
    dirty: bool,
) -> Result<Digests, Error> {
    let (impl_digest, files) = impl_digest_from(map, id, inputs, toolchain, dirty);
    let interface = interface_digest(root, map, id, tracked)?;
    let proof_key = proof_key_of(map, id, &impl_digest, interface.as_ref(), interfaces);
    Ok(Digests { id: id.to_string(), impl_digest, interface, proof_key, tests: None, files, bytes: 0 })
}

// ---------------------------------------------------------------------------------------------------------------
// THE INPUTS OF A DIGEST, FROM GIT'S OWN OBJECT IDS (08/12)
//
// WHY. Hashing 74.7 MB of file contents took 1.4 s for this tree and 7.9 s under load; 'git ls-files -s' answers the
// same question - every path and the object id of its content - in 4 ms, and 'git ls-tree -r <commit>' does it for a
// commit in 5 ms with no checkout at all. A digest that is a function of CONTENT does not need the content re-hashed
// when git already did it.
//
// THE ONE EXCEPTION, NAMED. A working tree that differs from what git records has no object ids for its changes, so a
// tree digest is only meaningful when the tree is clean. A dirty tree is REFUSED by name (with the count of paths that
// differ), and --allow-dirty digests the working bytes instead, under the namespace wa-impl-dirty-v1, so a proof of an
// uncommitted tree can never be mistaken for a proof of a commit.
pub const IMPL_NS: &str = "wa-impl-v2";
pub const IMPL_DIRTY_NS: &str = "wa-impl-dirty-v1";

#[derive(Debug, Clone, Serialize)]
pub struct Inputs {
    /// path -> object id, sorted by path
    pub ids: Vec<(String, String)>,
    /// how many paths git reports as changed (0 = clean)
    pub dirty: usize,
    /// "commit" or "index"
    pub mode: String,
}

fn git(root: &Path, args: &[&str]) -> Result<Vec<u8>, Error> {
    let output = std::process::Command::new("git")
        .arg("-C")
        .arg(root)
        .args(args)
        .output()
        .map_err(|error| Error::Io(root.to_path_buf(), error))?;
    if !output.status.success() {
        return Err(Error::Bad(format!(
            "git {} failed: {}",
            args.join(" "),
            String::from_utf8_lossy(&output.stderr).trim()
        )));
    }
    Ok(output.stdout)
}

/// How many paths git reports as changed. Untracked files count: a file git does not carry is not in a digest, and a
/// proof that silently ignored a new file would be a proof of something else.
pub fn dirty_paths(root: &Path) -> Result<usize, Error> {
    let out = git(root, &["status", "--porcelain", "-z"])?;
    Ok(out.split(|byte| *byte == 0).filter(|entry| !entry.is_empty()).count())
}

/// The tree's inputs: every path a module could own, with the object id git records for it.
/// Some(rev) reads that commit; None reads the index.
pub fn inputs(root: &Path, commit: Option<&str>) -> Result<Inputs, Error> {
    let dirty = dirty_paths(root)?;
    match commit {
        Some(rev) => {
            let out = git(root, &["ls-tree", "-r", "-z", rev])?;
            let mut ids = Vec::new();
            for entry in out.split(|byte| *byte == 0).filter(|entry| !entry.is_empty()) {
                let text = String::from_utf8_lossy(entry);
                let Some((meta, path)) = text.split_once('\t') else { continue };
                let mut fields = meta.split_whitespace();
                let (_mode, kind, oid) = (fields.next(), fields.next(), fields.next());
                if kind != Some("blob") {
                    // went in below this guard and planned nothing, because the keys it compared were equal). // a gitlink carries no blob and is not a file this engine digests
                }
                if let Some(oid) = oid {
                    ids.push((path.to_string(), oid.to_string()));
                }
            }
            ids.sort();
            Ok(Inputs { ids, dirty, mode: "commit".into() })
        }
        None => {
            let out = git(root, &["ls-files", "-s", "-z"])?;
            let mut ids = Vec::new();
            for entry in out.split(|byte| *byte == 0).filter(|entry| !entry.is_empty()) {
                let text = String::from_utf8_lossy(entry);
                let Some((meta, path)) = text.split_once('\t') else { continue };
                let mut fields = meta.split_whitespace();
                let (_mode, oid) = (fields.next(), fields.next());
                if let Some(oid) = oid {
                    ids.push((path.to_string(), oid.to_string()));
                }
            }
            ids.sort();
            Ok(Inputs { ids, dirty, mode: "index".into() })
        }
    }
}

/// A module's impl digest over its inputs' object ids: sha256(NS \0 toolchain \0 (path \0 oid \n)*).
/// The namespace word is part of the key, so a dirty digest and a commit digest cannot collide.
pub fn impl_digest_from(map: &Map, id: &str, inputs: &Inputs, toolchain: &str, dirty: bool) -> (String, usize) {
    let module = match map.get(id) {
        Some(module) => module,
        None => return (String::new(), 0),
    };
    let patterns: Vec<&str> = module.paths.iter().map(|pattern| pattern.as_str()).collect();
    let mut hasher = Sha256::new();
    let ns = if dirty { IMPL_DIRTY_NS } else { IMPL_NS };
    hasher.update(ns.as_bytes());
    hasher.update(b"\0");
    hasher.update(toolchain.as_bytes());
    hasher.update(b"\0");
    let mut files = 0;
    for (path, oid) in &inputs.ids {
        if !patterns.iter().any(|pattern| pattern_matches_fast(pattern, path)) {
            continue;
        }
        files += 1;
        hasher.update(path.as_bytes());
        hasher.update(b"\0");
        hasher.update(oid.as_bytes());
        hasher.update(b"\n");
    }
    (hex(&hasher.finalize()), files)
}

/// The commit this tree is checked out at, from git itself.
pub fn head_rev(root: &Path) -> Result<String, Error> {
    let out = git(root, &["rev-parse", "HEAD"])?;
    Ok(String::from_utf8_lossy(&out).trim().to_string())
}
