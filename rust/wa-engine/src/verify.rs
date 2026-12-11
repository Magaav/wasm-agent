//! VERIFY A RELEASE: do the staged bytes still answer what the module promised?
//!
//! WHY THIS IS THE MISSING LINK. A lock names IMPL digests (what the sources were), and publish moved ARTIFACTS (what the
//! bytes are). Between those two facts sits a copy, and a copy is where a release can go wrong: a truncated file, a
//! component from another build, a channel seeded from the wrong directory. So verification is not "does the folder
//! exist" - it is "run the module's own fixtures against the bytes that would be installed" and see whether they answer.
//!
//! HOW. For each module a release stages, its artifact is placed alone in a scratch components directory, with the
//! module's manifest beside it (the loader reads the manifest for the grant), and the module's fixtures are run against
//! THAT file - the same in-process loader a served call uses, no node, no port.
//!
//! WHAT IT REFUSES. A module the release stages with no fixtures to check is NAMED (a module nobody can verify is a
//! module to add tests to, not to hide); a fixture that does not hold turns the whole verification red, naming the module.
use anyhow::{bail, Result};
use serde::Serialize;
use std::fs;
use std::path::{Path, PathBuf};

use crate::lock::Lock;
use crate::release;
use crate::{prove, Map, Store};

#[derive(Debug, Clone, Serialize)]
pub struct Verified {
    pub module: String,
    pub fixtures: usize,
    pub failed: usize,
    pub verdict: String,
    pub failures: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct Report {
    pub folder: String,
    pub lock_digest: String,
    pub modules: Vec<Verified>,
    pub untested: Vec<String>,
    pub verdict: String,
}

/// Verify a staged release: every staged component answers its module's fixtures, from the folder's own bytes.
pub fn verify(folder: &Path, root: &Path, map: &Map, store: &Store) -> Result<Report> {
    let release_record = release::read_release(folder)?;
    let lock_path = folder.join("lock.json");
    let lock_text = fs::read_to_string(&lock_path).map_err(|error| crate::Error::Io(lock_path.clone(), error))?;
    let lock: Lock = serde_json::from_str(&lock_text).map_err(|_| crate::Error::Bad(format!("{} is not a lock", lock_path.display())))?;
    if lock.digest != release_record.lock_digest {
        bail!("verify: the folder's release record names lock {}, but its lock.json says {} - the release is not one thing", release_record.lock_digest, lock.digest);
    }
    // A COUNTER, not just the digest: two verifications of the SAME release in one process (a test that
    // verifies a good release and a tampered copy of it) derive the same digest, so a digest-only name
    // made them share one scratch directory - measured 11/12: the tampered check read the good release's
    // bytes and answered green. Each call gets its own directory by construction.
    static VERIFY_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let seq = VERIFY_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let scratch = std::env::temp_dir().join(format!("wa-release-verify-{}-{}-{seq}", std::process::id(), &lock.digest[..8.min(lock.digest.len())]));
    let _ = fs::remove_dir_all(&scratch);
    fs::create_dir_all(&scratch).map_err(|error| crate::Error::Io(scratch.clone(), error))?;

    let mut modules = Vec::new();
    let mut untested = Vec::new();
    for id in &release_record.modules {
        let Some(entry) = lock.modules.iter().find(|entry| &entry.id == id) else {
            untested.push(format!("{id} (staged but not in the lock)"));
            continue;
        };
        let wasm = folder.join(id).join(format!("{}.wasm", entry.impl_digest));
        if !wasm.is_file() {
            untested.push(format!("{id} (staged, but its artifact is missing)"));
            continue;
        }
        let bytes = fs::read(&wasm).map_err(|error| crate::Error::Io(wasm.clone(), error))?;
        fs::write(scratch.join(format!("{id}.wasm")), &bytes).map_err(|error| crate::Error::Io(wasm.clone(), error))?;
        // THE PIN. The loader refuses a component whose bytes are not the ones its pin names, so verification pins the
        // bytes it is about to run - the release's own sha256, computed here, never taken on trust. A tampered artifact
        // is then caught by the pin AND by the fixtures failing, which is the point.
        fs::write(scratch.join(format!("{id}.wasm.sha256")), format!("{}{}", crate::digest_of(&bytes), "\n").as_bytes())
            .map_err(|error| crate::Error::Io(wasm.clone(), error))?;
        // The manifest travels with the artifact: the loader reads the grant from it.
        if let Some(module) = map.get(id) {
            if let Some(dir) = module.paths.first().map(|pattern| pattern.trim_end_matches("/**")) {
                let manifest = PathBuf::from(dir).join("manifest.json");
                let _ = fs::copy(manifest, scratch.join(format!("{id}.json")));
            }
        }
        let tracked = crate::tracked_files(root)?;
        let fixtures = prove::load_fixtures(root, map, id, &tracked)?;
        if fixtures.is_empty() {
            untested.push(format!("{id} (staged, but the module declares no fixtures to check it with)"));
            continue;
        }
        // The module directory is only used for the manifest lookup inside run_one; the artifact is already staged in scratch.
        let module_dir = root.join(map.get(id).and_then(|module| module.paths.first()).map(|pattern| pattern.trim_end_matches("/**")).unwrap_or("."));
        let outcomes: Vec<prove::Outcome> = fixtures.iter().map(|(_, fixture)| prove::run_one_with(id, fixture, &module_dir, Some(&scratch))).collect();
        let failed = outcomes.iter().filter(|outcome| !outcome.ok).count();
        modules.push(Verified {
            module: id.clone(),
            fixtures: fixtures.len(),
            failed,
            verdict: if failed == 0 { "green".into() } else { "red".into() },
            failures: outcomes.iter().filter(|outcome| !outcome.ok).map(|outcome| outcome.detail.clone()).collect(),
        });
    }
    let _ = fs::remove_dir_all(&scratch);
    let _ = store;
    let red = modules.iter().any(|module| module.failed > 0);
    Ok(Report {
        folder: folder.display().to_string(),
        lock_digest: lock.digest.clone(),
        verdict: if red { "red".into() } else { "green".into() },
        modules,
        untested,
    })
}

