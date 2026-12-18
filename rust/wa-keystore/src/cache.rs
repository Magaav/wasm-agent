//! One user-key payload. No reallocations or unguarded copies of the table.
use super::*;
use ring::digest::{digest, SHA256};
use std::path::Path;

const NAME: &str = "wa-keystore-cache-v2";
const MAGIC: &[u8] = b"WAK2";
const ROW: usize = 64; // canonical path SHA256 || independent wrapping key
const MAX: usize = 128;
const LIMIT: usize = MAGIC.len() + MAX * ROW + 32;
type Key = Zeroizing<[u8; 32]>;
type Buffer = Zeroizing<Vec<u8>>;

pub(super) trait Store {
    fn load(&self, name: &str, limit: usize) -> Result<Option<Buffer>, Refusal>;
    fn save(&self, bytes: &[u8]) -> Result<(), Refusal>;
    fn remove(&self, name: &str) -> Result<(), Refusal>;
}
impl Store for i32 {
    fn load(&self, name: &str, limit: usize) -> Result<Option<Buffer>, Refusal> {
        read_payload(*self, name, limit)
    }
    fn save(&self, bytes: &[u8]) -> Result<(), Refusal> {
        add_in(*self, NAME, bytes)
    }
    fn remove(&self, name: &str) -> Result<(), Refusal> {
        release(*self, name);
        Ok(())
    }
}

// nsfs pins the same inode across processes in the user namespace, even with
// PrivateTmp, different homes or different mount namespaces. No lockfile to
// replace. Bound contention (including a foreign holder); never proceed unlocked.
fn guard() -> Result<std::fs::File, Refusal> {
    let file = std::fs::File::open("/proc/self/ns/user").map_err(|_| Refusal("cache_lock"))?;
    let until = std::time::Instant::now() + std::time::Duration::from_secs(3);
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(file),
            Err(std::fs::TryLockError::WouldBlock) if std::time::Instant::now() < until => {
                std::thread::sleep(std::time::Duration::from_millis(2))
            }
            _ => return Err(Refusal("cache_lock")),
        }
    }
}

fn validate(bytes: &[u8]) -> Result<usize, Refusal> {
    if !(MAGIC.len() + ROW + 32..=LIMIT).contains(&bytes.len()) || !bytes.starts_with(MAGIC) {
        return Err(Refusal::bad_payload());
    }
    let end = bytes.len() - 32;
    let rows = &bytes[MAGIC.len()..end];
    if !rows.len().is_multiple_of(ROW) || digest(&SHA256, &bytes[..end]).as_ref() != &bytes[end..] {
        return Err(Refusal::bad_payload());
    }
    for (i, row) in rows.chunks_exact(ROW).enumerate() {
        if rows[..i * ROW]
            .chunks_exact(ROW)
            .any(|old| old[..32] == row[..32] || old[32..] == row[32..])
        {
            return Err(Refusal::bad_payload());
        }
    }
    Ok(end)
}

pub(super) enum Action {
    Read,
    Create,
    Forget,
}
fn extract(bytes: &[u8]) -> Result<Key, Refusal> {
    if bytes.len() != 32 {
        return Err(Refusal::bad_payload());
    }
    let mut k = Zeroizing::new([0; 32]);
    k.copy_from_slice(bytes);
    Ok(k)
}

fn remove(store: &impl Store, name: &str) -> Result<(), Refusal> {
    store.remove(name)?;
    if store.load(name, LIMIT)?.is_some() {
        return Err(Refusal("cache_unlink"));
    }
    Ok(())
}

pub(super) fn access(
    store: &impl Store,
    dir: &Path,
    action: Action,
) -> Result<Option<Key>, Refusal> {
    use std::os::unix::ffi::OsStrExt;
    let canonical = dir.canonicalize().map_err(|_| Refusal("cache_path"))?;
    let id = digest(&SHA256, canonical.as_os_str().as_bytes());
    let legacy = description(&canonical);
    let _guard = guard()?;
    let mut bytes = Zeroizing::new(vec![0; LIMIT]);
    let mut end = if let Some(existing) = store.load(NAME, LIMIT)? {
        let end = validate(&existing)?;
        bytes[..end].copy_from_slice(&existing[..end]);
        end
    } else {
        bytes[..MAGIC.len()].copy_from_slice(MAGIC);
        MAGIC.len()
    };
    let pos = (MAGIC.len()..end)
        .step_by(ROW)
        .find(|&p| &bytes[p..p + 32] == id.as_ref());
    // Old entries remain authoritative and are never copied into the table.
    if let Some(old) = store.load(&legacy, 32)? {
        // A mixed-version writer could leave two candidates. Do not report
        // a successful lock while another key for the same path survives.
        if pos.is_some() {
            return Err(Refusal("cache_ambiguous"));
        }
        let key = extract(&old)?;
        if matches!(action, Action::Forget) {
            remove(store, &legacy)?;
        }
        return Ok(Some(key));
    }
    let result = match (pos, action) {
        (Some(p), Action::Forget) => {
            let k = extract(&bytes[p + 32..p + ROW])?;
            end -= ROW;
            if end == MAGIC.len() {
                remove(store, NAME)?;
                return Ok(Some(k));
            }
            bytes.copy_within(end..end + ROW, p);
            k
        }
        (Some(p), _) => return extract(&bytes[p + 32..p + ROW]).map(Some),
        (None, Action::Create) => {
            if end + ROW + 32 > LIMIT {
                return Err(Refusal("cache_full"));
            }

            bytes[end..end + 32].copy_from_slice(id.as_ref());
            end += ROW;
            let key = &mut bytes[end - 32..end];
            ring::rand::SystemRandom::new()
                .fill(key)
                .map_err(|_| Refusal::entropy())?;
            extract(key)?
        }
        (None, _) => return Ok(None),
    };
    let sum = digest(&SHA256, &bytes[..end]);
    bytes[end..end + 32].copy_from_slice(sum.as_ref());
    let payload = &bytes[..end + 32];
    validate(payload)?;
    store.save(payload)?;
    if store.load(NAME, LIMIT)?.as_deref().map(Vec::as_slice) != Some(payload) {
        return Err(Refusal::not_read_back());
    }
    Ok(Some(result))
}

#[cfg(test)]
#[path = "cache_tests.rs"]
mod tests;
