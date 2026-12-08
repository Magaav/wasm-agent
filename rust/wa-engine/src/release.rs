//! A RELEASE: a staged folder built from a channel, and the pointer that makes one live.
//!
//! WHY A POINTER. Law 4: a version folder is staged, sealed, and then a pointer moves to it - and rollback is the same
//! move (1663 us measured, against a reinstall that takes minutes). So a release here is a DIRECTORY (one per lock
//! digest, holding that lock's artifacts and the lock itself) plus a pointer file naming the live one. Activating is an
//! atomic rename over the pointer, so a reader sees the old release or the new one and never a half-moved state.
//!
//! WHAT IT REFUSES. A pointer to a folder that is not there, and a folder whose own lock digest does not match its name:
//! a release directory that lies about which lock it holds is worse than none.
use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};

use crate::lock::{self, Lock};
use crate::{Map, Store};

pub const RELEASE_V: u32 = 1;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Release {
    pub v: u32,
    /// the lock's own digest: the name of the folder, and the identity of what is staged
    pub lock_digest: String,
    pub commit: String,
    pub modules: Vec<String>,
}

/// The folder a lock's release lives in, under the releases root.
pub fn folder_for(releases: &Path, lock_digest: &str) -> PathBuf {
    releases.join(lock_digest)
}

/// Stage a lock: copy its artifacts from the channel into `releases/<lock_digest>/`, and write the release record
/// beside them. Staging the same lock twice is a no-op - the folder is the lock's, not the run's.
pub fn stage(map: &Map, lock: &Lock, channel: &Path, releases: &Path) -> Result<(PathBuf, bool)> {
    let folder = folder_for(releases, &lock.digest);
    let record = folder.join("release.json");
    if record.is_file() {
        return Ok((folder, false));
    }
    fs::create_dir_all(&folder).map_err(|error| crate::Error::Io(folder.clone(), error))?;
    let mut staged = Vec::new();
    for entry in &lock.modules {
        let kind = map.get(&entry.id).map(|module| module.kind.as_str()).unwrap_or("unknown");
        if !matches!(kind, "wasi-component" | "plugin") {
            continue;
        }
        let from = crate::publish::channel_path(channel, &entry.id, &entry.impl_digest);
        if !from.is_file() {
            continue; // optional: publish names what it could not find; staging copies what is there
        }
        let to = folder.join(&entry.id).join(format!("{}.wasm", entry.impl_digest));
        if let Some(parent) = to.parent() {
            fs::create_dir_all(parent).map_err(|error| crate::Error::Io(parent.to_path_buf(), error))?;
        }
        fs::copy(&from, &to).map_err(|error| crate::Error::Io(from.clone(), error))?;
        staged.push(entry.id.clone());
    }
    let release = Release { v: RELEASE_V, lock_digest: lock.digest.clone(), commit: lock.commit.clone(), modules: staged };
    // The lock itself travels with the release: a folder that cannot show which lock it holds cannot be verified.
    let lock_text = serde_json::to_string_pretty(lock).unwrap_or_default();
    fs::write(folder.join("lock.json"), lock_text.as_bytes()).map_err(|error| crate::Error::Io(folder.join("lock.json"), error))?;
    let temp = record.with_extension("tmp");
    fs::write(&temp, serde_json::to_string_pretty(&release).unwrap_or_default().as_bytes())
        .map_err(|error| crate::Error::Io(temp.clone(), error))?;
    fs::rename(&temp, &record).map_err(|error| crate::Error::Io(record.clone(), error))?;
    Ok((folder, true))
}

/// Where the pointer lives: a file naming the live folder, beside the releases.
pub fn pointer_path(state: &Path) -> PathBuf {
    state.join("current")
}

/// The live release's folder name, or None when nothing is live yet.
pub fn current(state: &Path) -> Result<Option<String>> {
    let pointer = pointer_path(state);
    match fs::read_to_string(&pointer) {
        Ok(text) => Ok(Some(text.trim().to_string())),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(crate::Error::Io(pointer, error).into()),
    }
}

/// Move the pointer to a staged folder. Rollback is this same call with the previous folder's name.
pub fn activate(state: &Path, releases: &Path, folder: &str) -> Result<String> {
    let target = releases.join(folder);
    if !target.is_dir() {
        bail!("activate: no staged release at {} - a pointer may only name a folder that is there", target.display());
    }
    // The folder must agree with its own record, or a release is not what its name says.
    let record = target.join("release.json");
    let text = fs::read_to_string(&record).map_err(|error| crate::Error::Io(record.clone(), error))?;
    let release: Release = serde_json::from_str(&text).map_err(|_| crate::Error::Bad(format!("{} is not a release record", record.display())))?;
    if release.lock_digest != folder {
        bail!("activate: {} holds lock {} - a folder that lies about its lock is not installed", folder, release.lock_digest);
    }
    fs::create_dir_all(state).map_err(|error| crate::Error::Io(state.to_path_buf(), error))?;
    let pointer = pointer_path(state);
    let temp = pointer.with_extension("tmp");
    fs::write(&temp, format!("{folder}\n").as_bytes()).map_err(|error| crate::Error::Io(temp.clone(), error))?;
    // rename(2) over the pointer: a reader sees the old target or the new one, never a half-written pointer.
    fs::rename(&temp, &pointer).map_err(|error| crate::Error::Io(pointer.clone(), error))?;
    Ok(folder.to_string())
}

/// Read a staged release's record (for a caller that wants to see what is live).
pub fn read_release(folder: &Path) -> Result<Release> {
    let record = folder.join("release.json");
    let text = fs::read_to_string(&record).map_err(|error| crate::Error::Io(record.clone(), error))?;
    let release: Release = serde_json::from_str(&text)
        .map_err(|_| crate::Error::Bad(format!("{} is not a release record", record.display())))?;
    Ok(release)
}

/// Keeping the imports honest: a release never reads a store, it copies from a channel. Named here so the compiler does
/// not have to be the one that says it.
#[allow(dead_code)]
fn _types(_: &Store, _: &lock::Lock) {}
