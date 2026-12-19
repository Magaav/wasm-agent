//! A LOCK: every module's digests for one commit, and the check that the store can back it.
//!
//! WHY IT IS DATA AND NOT A COMMAND'S OUTPUT. A release is "these exact modules", and a deploy is a pointer move to a
//! staged copy of them (law 4). Both need the same answer written down: one entry per module - impl, interface, proof
//! key, file count - under a digest of the whole body, so a lock that was edited after it was built is refused rather
//! than installed. Nothing here reads a branch, a worktree or a clock: the lock names a commit and the digests of what
//! that commit contains.
//!
//! WHAT IT DOES NOT DO, YET. It carries no signature. The brief's "signed lock" belongs with the release path, which
//! already holds the key (config/release-keys.txt); inventing a second signing scheme here would be a second answer to
//! "who vouches for these bytes" (law 17). Until then, what this file guarantees is narrower and stated: the body's own
//! digest, and that every module a lock names has a proof in the store.
use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::Path;

use crate::{digests_for_inputs, inputs, interface_digest, tracked_files, Map, Store};

pub const LOCK_V: u32 = 1;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Entry {
    pub id: String,
    pub impl_digest: String,
    pub interface: Option<String>,
    pub proof_key: String,
    pub files: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Lock {
    pub v: u32,
    pub commit: String,
    pub paths: usize,
    pub toolchain: String,
    pub engine: String,
    pub modules: Vec<Entry>,
    /// sha256 of the canonical body above, this field excluded: one byte of edit and the lock stops matching itself.
    pub digest: String,
}

/// The digest of a lock's body. Kept in one place so `build` and `verify` cannot disagree about what is covered.
pub fn body_digest(lock: &Lock) -> Result<String> {
    let body = serde_json::json!({
        "v": lock.v,
        "commit": lock.commit,
        "paths": lock.paths,
        "toolchain": lock.toolchain,
        "engine": lock.engine,
        "modules": lock.modules,
    });
    Ok(crate::digest_of(body.to_string().as_bytes()))
}

/// Build the lock for the tree that is checked out: one entry per module in the map, sorted by id.
pub fn build(root: &Path, map: &Map, toolchain: &str) -> Result<Lock> {
    let tracked = tracked_files(root)?;
    let ids = inputs(root, None)?;
    if ids.dirty > 0 {
        bail!("lock: {} path(s) differ from git's record, so they have no object id; a lock names a commit or a clean tree", ids.dirty);
    }
    let mut interfaces: BTreeMap<String, Option<String>> = BTreeMap::new();
    for module in &map.modules {
        interfaces.insert(module.id.clone(), interface_digest(root, map, &module.id, &tracked)?);
    }
    let mut modules = Vec::with_capacity(map.modules.len());
    for module in &map.modules {
        let digests = digests_for_inputs(root, map, &module.id, &tracked, toolchain, &interfaces, &ids, false)?;
        modules.push(Entry {
            id: digests.id,
            impl_digest: digests.impl_digest,
            interface: digests.interface,
            proof_key: digests.proof_key,
            files: digests.files,
        });
    }
    modules.sort_by(|left, right| left.id.cmp(&right.id));
    let engine = digests_for_inputs(root, map, "wa-engine", &tracked, toolchain, &interfaces, &ids, false)
        .map(|digests| digests.impl_digest)
        .unwrap_or_default();
    let mut lock = Lock {
        v: LOCK_V,
        commit: crate::head_rev(root)?,
        paths: ids.ids.len(),
        toolchain: toolchain.to_string(),
        engine,
        modules,
        digest: String::new(),
    };
    lock.digest = body_digest(&lock)?;
    Ok(lock)
}

/// Does the store hold every proof this lock names? `require` narrows the question to named modules; empty means all.
/// A missing proof is named by module: a lock that would install something nobody proved is refused before it moves.
pub fn verify(lock: &Lock, store: &Store, require: &[String]) -> Result<()> {
    if lock.v != LOCK_V {
        bail!("lock: version {} is not {LOCK_V}", lock.v);
    }
    let expected = body_digest(lock)?;
    if expected != lock.digest {
        bail!("lock: its body hashes to {expected} but it says {} - it was edited after it was built", lock.digest);
    }
    let mut missing = Vec::new();
    for entry in &lock.modules {
        if !require.is_empty() && !require.iter().any(|id| id == &entry.id) {
            continue;
        }
        if store.get("proofs", &entry.proof_key)?.is_none() {
            missing.push(entry.id.clone());
        }
    }
    if !missing.is_empty() {
        bail!("lock: the store has no proof for {} - prove them before this lock is released", missing.join(", "));
    }
    Ok(())
}

/// Read a lock from a file, refusing anything that is not one by name.
pub fn read(path: &Path) -> Result<Lock> {
    let text = std::fs::read_to_string(path).with_context(|| format!("cannot read {}", path.display()))?;
    let lock: Lock = serde_json::from_str(&text).with_context(|| format!("{} is not a lock", path.display()))?;
    Ok(lock)
}
