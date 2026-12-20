//! Native adapter for Journal's warning-only WhatsApp media-storage policy. The
//! pinned index worker is the verifier of eligibility, size and plaintext digest;
//! only its cache publication enters this adapter, never a query or a heartbeat.
use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, Weak};

const PREFIX: &[u8] = b"ix/media-cache/";
const UNAVAILABLE: &str = "media_journal_unavailable";
const WARNING: &str = "warning";
const CLEAR: &str = "no_open_incident";
static SOURCE: Mutex<Weak<AtomicBool>> = Mutex::new(Weak::new());

pub(crate) struct Adapter {
    path: PathBuf,
    readable: Arc<AtomicBool>,
}

fn path(components: &Path) -> PathBuf {
    components.join("whatsapp-media-journal.sqlite")
}

impl Adapter {
    pub(crate) fn for_service(name: &str, config: Option<&str>, storage: bool) -> Option<Self> {
        if !storage || name != "wa-whatsapp" {
            return None;
        }
        let cfg: serde_json::Value = serde_json::from_str(config?).ok()?;
        if cfg["index"].as_bool() == Some(false)
            || cfg["index_media_intake"].as_bool() != Some(true)
            || cfg["index_media_journal"].as_bool() != Some(true)
        {
            return None;
        }
        let adapter = Self::at(path(&crate::components::component_dir()));
        *SOURCE.lock().ok()? = Arc::downgrade(&adapter.readable);
        Some(adapter)
    }

    pub(crate) fn at(path: PathBuf) -> Self {
        Self {
            path,
            readable: Arc::new(AtomicBool::new(true)),
        }
    }

    pub(crate) fn is_slot(key: &[u8]) -> bool {
        key.starts_with(PREFIX)
    }

    pub(crate) fn publish(
        &self,
        key: &[u8],
        value: &[u8],
        write: impl FnOnce() -> Result<(), String>,
    ) -> Result<(), String> {
        // Fixed-width private generation: owner (chat/message) plus plaintext (size/digest).
        // Check the slot/owner relationship and the worker's maximum before hashing.
        self.readable.store(false, Ordering::SeqCst);
        if value.len() <= 32
            || value.len() > 32 + 512 * 1024
            || key != format!("ix/media-cache/{:02x}", value[0]).as_bytes()
        {
            return Err("media_journal_invalid_slot".into());
        }
        let generation = ring::digest::digest(&ring::digest::SHA256, value);
        let generation = generation.as_ref();
        let unavailable = |_| UNAVAILABLE.to_string();
        let mut db = Connection::open(&self.path).map_err(unavailable)?;
        wa_sqlite::tune_wait(&db).map_err(unavailable)?;
        // A rollback journal keeps a read-only Fleetview sample from needing WAL sidecars.
        db.execute_batch("PRAGMA synchronous=FULL")
            .map_err(unavailable)?;
        db.execute_batch(
            "CREATE TABLE IF NOT EXISTS media (
            singleton INTEGER PRIMARY KEY CHECK(singleton=1),
            revision INTEGER NOT NULL CHECK(revision>0),
            state INTEGER NOT NULL CHECK(state IN (0,1,2)),
            generation BLOB CHECK((state=0 AND generation IS NULL) OR
                (state<>0 AND generation IS NOT NULL AND length(generation)=32))
        )",
        )
        .map_err(unavailable)?;
        let tx = db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(unavailable)?;
        let (old, bound): (i64, Option<Vec<u8>>) = tx
            .query_row(
                "SELECT revision,generation FROM media WHERE singleton=1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(unavailable)?
            .unwrap_or((0, None));
        if bound.as_deref().is_some_and(|old| old != generation) {
            // Single bound incident. Do not attempt unrelated writes that we could not account for.
            self.readable.store(true, Ordering::SeqCst);
            return Err("media_journal_generation_bound".into());
        }
        let revision = old.checked_add(1).ok_or(UNAVAILABLE)?;
        // Intention is durable *before* touching cache storage. An interrupted or unrecordable
        // outcome stays unknown across restart, never a reassuring empty snapshot.
        tx.execute(
            "INSERT INTO media VALUES(1,?1,1,?2) ON CONFLICT(singleton) DO UPDATE
            SET revision=excluded.revision,state=1,generation=excluded.generation",
            params![revision, generation],
        )
        .map_err(unavailable)?;
        tx.commit().map_err(unavailable)?;
        let result = write();
        let (state, binding) = if result.is_ok() {
            (0, None)
        } else {
            (2, Some(generation))
        };
        if db.execute("UPDATE media SET state=?1,generation=?2 WHERE singleton=1 AND revision=?3 AND state=1",
            params![state,binding,revision]).map_err(unavailable)? != 1 {
            return Err(UNAVAILABLE.into());
        }
        self.readable.store(true, Ordering::SeqCst);
        result.map_err(|_| "media_cache_storage_stalled".into())
    }
}

impl Drop for Adapter {
    fn drop(&mut self) {
        self.readable.store(false, Ordering::SeqCst);
    }
}

pub(crate) fn read(path: &Path) -> Option<&'static str> {
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY).ok()?;
    wa_sqlite::tune_read_only(&db).ok()?;
    match db
        .query_row("SELECT state FROM media WHERE singleton=1", [], |r| {
            r.get::<_, i64>(0)
        })
        .ok()?
    {
        0 => Some(CLEAR),
        2 => Some(WARNING),
        _ => None,
    }
}

/// No path, row, occurrence, generation or storage error can cross the fleet boundary.
pub fn status() -> Option<&'static str> {
    let source = SOURCE.lock().ok()?.upgrade()?;
    if !source.load(Ordering::SeqCst) {
        return None;
    }
    let status = read(&path(&crate::components::component_dir()));
    // The runner may have stopped or refused a write while the read was in flight.
    if !SOURCE.lock().ok()?.ptr_eq(&Arc::downgrade(&source)) || !source.load(Ordering::SeqCst) {
        return None;
    }
    status
}
