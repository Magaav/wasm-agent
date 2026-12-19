//! PUBLISH: put a lock's artifacts into a channel, uploading only what the channel does not already have.
//!
//! WHY "ONLY WHAT IT LACKS" IS THE WHOLE POINT. A release used to ship a 55.6 MB host artifact for a Lua-only change
//! (law 3: 1.6 MB when only the changed parts move). A lock names each module by digest, so publishing is a set
//! difference: what the channel already holds is done, and the rest moves. A second publish of the same lock uploads
//! nothing - which is also the judge.
//!
//! WHERE AN ARTIFACT COMES FROM, AND WHAT IS REFUSED. An artifact lives in the content-addressed store under its impl
//! digest; the store is seeded from the directory components are built into (WA_COMPONENTS_DIR, default
//! ~/.wasm-agent/components). A lock that names a module with no artifact anywhere is refused BY NAME, and refused
//! BEFORE anything is copied, so a channel is never left half published.
//!
//! WHAT IT DOES NOT DO YET: no signature (the release path holds the key), no upload transport (a channel is a
//! directory here), and only the kinds that have an artifact today. Other kinds are counted and named, never silently
//! skipped.
use anyhow::{bail, Result};
use serde::Serialize;
use std::fs;
use std::path::{Path, PathBuf};

use crate::lock::Lock;
use crate::{Map, Store};

#[derive(Debug, Clone, Serialize, Default)]
pub struct Report {
    pub uploaded: Vec<String>,
    pub already: Vec<String>,
    pub missing: Vec<String>,
    pub not_artifact: Vec<String>,
    /// A kind that MAY carry an artifact but has none here: named, never silently skipped, and never a refusal.
    pub optional_missing: Vec<String>,
}

/// Kinds that carry an artifact, and which of them a deployment cannot do without.
///
/// A COMPONENT is required: it is what a node installs and serves, and a lock naming one nobody built must not pass.
/// A PLUGIN is optional: plugins are opt-in and may simply not be built on this machine, so its absence is NAMED in
/// optional_missing rather than refusing the whole publish (measured 08/12: the three plugins under rust/plugins are
/// not built by scripts/build-components.sh, and refusing on them blocked every release).
fn artifact_requirement(kind: &str) -> Requirement {
    match kind {
        "wasi-component" => Requirement::Required,
        "plugin" => Requirement::Optional,
        _ => Requirement::None,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Requirement {
    Required,
    Optional,
    None,
}

/// Where a module's artifact sits inside a channel: per module, under its impl digest, so two versions coexist and a
/// pointer can name either.
pub fn channel_path(channel: &Path, id: &str, impl_digest: &str) -> PathBuf {
    channel.join(id).join(format!("{impl_digest}.wasm"))
}

/// The bytes of one module's artifact: from the store if it is there, else seeded from `source` (a built component).
pub fn artifact_bytes(store: &Store, source: Option<&Path>, id: &str, impl_digest: &str) -> Result<Option<Vec<u8>>> {
    if let Some(bytes) = store.get("artifacts", impl_digest)? {
        return Ok(Some(bytes));
    }
    if let Some(dir) = source {
        let candidate = dir.join(format!("{id}.wasm"));
        if candidate.is_file() {
            let bytes = fs::read(&candidate).map_err(|error| crate::Error::Io(candidate.clone(), error))?;
            store.put_over("artifacts", impl_digest, &bytes)?;
            return Ok(Some(bytes));
        }
    }
    Ok(None)
}

/// Publish a lock into a channel. Two passes on purpose: every artifact a lock needs is found first, and only then is
/// anything copied - a refusal leaves the channel exactly as it was.
pub fn publish(map: &Map, lock: &Lock, store: &Store, channel: &Path, source: Option<&Path>) -> Result<Report> {
    publish_with_missing(map, lock, store, channel, source, None)
}

/// Emit required component IDs for the release builder without parsing a human diagnostic.
/// Clear previous results before probing so unrelated errors cannot request a stale rebuild.
pub fn publish_with_missing(
    map: &Map, lock: &Lock, store: &Store, channel: &Path, source: Option<&Path>, missing: Option<&Path>,
) -> Result<Report> {
    if let Some(path) = missing {
        fs::write(path, "")?;
    }
    let mut required = Vec::new();
    let mut report = Report::default();
    let mut planned: Vec<(String, String, PathBuf)> = Vec::new();
    for entry in &lock.modules {
        let kind = map.get(&entry.id).map(|module| module.kind.as_str()).unwrap_or("unknown");
        let requirement = artifact_requirement(kind);
        if requirement == Requirement::None {
            report.not_artifact.push(entry.id.clone());
            continue;
        }
        let target = channel_path(channel, &entry.id, &entry.impl_digest);
        if target.is_file() {
            report.already.push(entry.id.clone());
            continue;
        }
        match artifact_bytes(store, source, &entry.id, &entry.impl_digest)? {
            Some(bytes) => planned.push((entry.id.clone(), entry.impl_digest.clone(), target.clone())),
            None => {
                let named = format!("{} ({})", entry.id, &entry.impl_digest[..12.min(entry.impl_digest.len())]);
                if requirement == Requirement::Required {
                    required.push(entry.id.as_str());
                    report.missing.push(named);
                } else {
                    report.optional_missing.push(named);
                }
            }
        }
    }
    if !report.missing.is_empty() {
        if let Some(path) = missing {
            fs::write(path, format!("{}\n", required.join("\n")))?;
        }
        bail!(
            "publish: no artifact for {} - nothing was uploaded, and a channel may not hold a module nobody built",
            report.missing.join(", ")
        );
    }
    for (id, _impl_digest, target) in planned {
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent).map_err(|error| crate::Error::Io(parent.to_path_buf(), error))?;
        }
        // Copy atomically: a reader never sees half a module.
        let temp = target.with_extension("tmp");
        {
            let bytes = artifact_bytes(store, None, &id, &_impl_digest)?.unwrap_or_default();
            fs::write(&temp, &bytes).map_err(|error| crate::Error::Io(temp.clone(), error))?;
        }
        fs::rename(&temp, &target).map_err(|error| crate::Error::Io(target.clone(), error))?;
        report.uploaded.push(id);
    }
    Ok(report)
}
