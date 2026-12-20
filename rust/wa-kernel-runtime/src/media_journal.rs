//! Composition boundary: the WhatsApp worker verifies eligible plaintext, the
//! cache supplies durable-write evidence, and Journal WASI owns incident policy.
use rusqlite::{params, Connection, OpenFlags};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, Weak};
use wasmtime::component::{Component, HasSelf, Linker};
use wasmtime::{Engine, Store, StoreLimits, StoreLimitsBuilder};

wasmtime::component::bindgen!({path: "../components/journal-pilot/wit", world: "journal"});
use exports::wa::journal::report::Severity;
use wa::journal::state::{Failure, Host, IncidentState};

const UNAVAILABLE: &str = "media_journal_unavailable";
const BOUND: &str = "media_journal_generation_bound";
static SOURCE: Mutex<Weak<Source>> = Mutex::new(Weak::new());

pub(crate) struct Adapter(Arc<Source>);

struct Source {
    path: PathBuf,
    component: Option<Component>,
    // Also protects the live sample from an unacknowledged publication in this process.
    readable: Mutex<bool>,
}

struct State {
    db: Connection,
    evidence: Option<Evidence>,
    limits: StoreLimits,
}

enum Evidence {
    StorageRefused,
    DurableAt(u64),
}

impl Host for State {
    fn load(&mut self) -> Result<IncidentState, Failure> {
        self.db
            .query_row(
                "SELECT revision,occurrences FROM journal WHERE id=1",
                [],
                |r| {
                    Ok(IncidentState {
                        revision: r.get(0)?,
                        occurrences: r.get(1)?,
                    })
                },
            )
            .map_err(|_| Failure::Unavailable)
    }

    fn reporter_authorized(&mut self) -> bool {
        self.evidence.is_some()
    }

    fn recovery_verified(&mut self, revision: u64) -> bool {
        matches!(self.evidence, Some(Evidence::DurableAt(verified)) if verified == revision)
    }

    fn commit(&mut self, previous: u64, next: IncidentState) -> Result<(), Failure> {
        match self.evidence {
            Some(Evidence::StorageRefused) if next.occurrences != 0 => (),
            Some(Evidence::DurableAt(revision))
                if next.occurrences == 0 && revision == previous =>
            {
                ()
            }
            _ => return Err(Failure::Denied),
        }
        if previous.checked_add(1) != Some(next.revision) {
            return Err(Failure::Unavailable);
        }
        let changed = self.db.execute(
            "UPDATE journal SET revision=?1,occurrences=?2 WHERE id=1 AND pending=1 AND revision=?3",
            params![next.revision, next.occurrences, previous],
        ).map_err(|_| Failure::Unavailable)?;
        if changed != 1 {
            return Err(Failure::Unavailable);
        }
        // The acknowledgement must already be durable when WASI commit returns.
        self.finish().map_err(|_| Failure::Unavailable)
    }
}

impl State {
    fn finish(&mut self) -> Result<(), String> {
        self.db
            .execute_batch(
                "UPDATE journal SET pending=0,
            generation=CASE WHEN occurrences=0 THEN NULL ELSE generation END WHERE id=1;
            COMMIT",
            )
            .map_err(|_| UNAVAILABLE.into())
    }
}

fn engine() -> Option<&'static Engine> {
    static ENGINE: OnceLock<Option<Engine>> = OnceLock::new();
    ENGINE
        .get_or_init(|| Engine::new(wasmtime::Config::new().consume_fuel(true)).ok())
        .as_ref()
}

impl Source {
    fn instantiate(&self, db: Connection) -> Option<(Store<State>, Journal)> {
        let engine = engine()?;
        let component = self.component.as_ref()?;
        let mut linker = Linker::new(engine);
        Journal::add_to_linker::<_, HasSelf<_>>(&mut linker, |state| state).ok()?;
        let mut store = Store::new(
            engine,
            State {
                db,
                evidence: None,
                limits: StoreLimitsBuilder::new()
                    .memory_size(2 << 20)
                    .instances(8)
                    .build(),
            },
        );
        store.limiter(|s| &mut s.limits);
        store.set_fuel(100_000).ok()?;
        let journal = Journal::instantiate(&mut store, component, &linker).ok()?;
        Some((store, journal))
    }

    fn status(&self) -> Option<&'static str> {
        let readable = self.readable.try_lock().ok()?;
        if !*readable {
            return None;
        }
        let db = Connection::open_with_flags(&self.path, OpenFlags::SQLITE_OPEN_READ_ONLY).ok()?;
        wa_sqlite::tune_read_only(&db).ok()?;
        db.execute_batch("BEGIN").ok()?;
        if db
            .query_row("SELECT pending FROM journal WHERE id=1", [], |r| {
                r.get::<_, bool>(0)
            })
            .ok()?
        {
            return None;
        }
        let (mut store, journal) = self.instantiate(db)?;
        match journal
            .wa_journal_read()
            .call_open_media_storage_stalled(&mut store)
            .ok()?
            .ok()?
        {
            Some(_) => Some("warning"),
            None => Some("no_open_incident"),
        }
    }
}

impl Adapter {
    pub(crate) fn for_service(name: &str, config: Option<&str>, storage: bool) -> Option<Self> {
        Self::for_service_in(&crate::components::component_dir(), name, config, storage)
    }

    pub(crate) fn for_service_in(
        dir: &Path,
        name: &str,
        config: Option<&str>,
        storage: bool,
    ) -> Option<Self> {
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
        let component = crate::components::load_in(dir, "journal-pilot")
            .ok()
            .and_then(|installed| {
                crate::components::compiled(engine()?, &installed.sha256, &installed.bytes).ok()
            });
        let source = Arc::new(Source {
            path: dir.join("whatsapp-media-journal.sqlite"),
            component,
            readable: Mutex::new(true),
        });
        *SOURCE.lock().unwrap_or_else(|err| err.into_inner()) = Arc::downgrade(&source);
        Some(Self(source))
    }

    pub(crate) fn is_slot(key: &[u8]) -> bool {
        key.starts_with(b"ix/media-cache/")
    }

    pub(crate) fn publish(
        &self,
        key: &[u8],
        value: &[u8],
        write: impl FnOnce() -> Result<(), String>,
    ) -> Result<(), String> {
        let mut readable = self.0.readable.lock().map_err(|_| UNAVAILABLE)?;
        if value.len() <= 32
            || value.len() > 32 + 512 * 1024
            || key != format!("ix/media-cache/{:02x}", value[0]).as_bytes()
        {
            return Err("media_journal_invalid_slot".into());
        }
        let before = std::mem::replace(&mut *readable, false);
        let generation = ring::digest::digest(&ring::digest::SHA256, value);
        let generation = generation.as_ref();
        let unavailable = |_| UNAVAILABLE.to_string();
        if self.0.component.is_none() {
            return Err(UNAVAILABLE.into());
        }
        let db = Connection::open(&self.0.path).map_err(unavailable)?;
        wa_sqlite::tune_wait(&db).map_err(unavailable)?;
        db.execute_batch("PRAGMA synchronous=FULL")
            .map_err(unavailable)?;
        // Refuse a ledger from the native prototype rather than silently discard its binding.
        if db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='media')",
                [],
                |r| r.get::<_, bool>(0),
            )
            .map_err(unavailable)?
        {
            return Err(UNAVAILABLE.into());
        }
        db.execute_batch("BEGIN IMMEDIATE;
            CREATE TABLE IF NOT EXISTS journal (
              id INTEGER PRIMARY KEY CHECK(id=1),
              revision INTEGER NOT NULL CHECK(revision>=0),
              occurrences INTEGER NOT NULL CHECK(occurrences BETWEEN 0 AND revision),
              attempt INTEGER NOT NULL CHECK(attempt>=0),
              pending INTEGER NOT NULL CHECK(pending IN (0,1)),
              generation BLOB CHECK(((pending=1 OR occurrences>0) AND generation IS NOT NULL AND length(generation)=32)
                OR (pending=0 AND occurrences=0 AND generation IS NULL))
            );
            INSERT OR IGNORE INTO journal VALUES(1,0,0,0,0,NULL)").map_err(unavailable)?;
        let (attempt, bound): (i64, Option<Vec<u8>>) = db
            .query_row(
                "SELECT attempt,generation FROM journal WHERE id=1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .map_err(unavailable)?;
        if bound.as_deref().is_some_and(|old| old != generation) {
            *readable = before;
            return Err(BOUND.into());
        }
        let next = attempt.checked_add(1).ok_or(UNAVAILABLE)?;
        db.execute(
            "UPDATE journal SET pending=1,generation=?1,attempt=?2 WHERE id=1",
            params![generation, next],
        )
        .map_err(unavailable)?;
        db.execute_batch("COMMIT; BEGIN IMMEDIATE")
            .map_err(unavailable)?;
        // Another process may have superseded the intention before this transaction acquired its lock.
        let (attempt, revision): (i64, u64) = db
            .query_row(
                "SELECT attempt,revision FROM journal WHERE id=1 AND pending=1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .map_err(unavailable)?;
        if attempt != next {
            return Err(UNAVAILABLE.into());
        }
        let (mut store, journal) = self.0.instantiate(db).ok_or(UNAVAILABLE)?;
        let report = journal.wa_journal_report();
        let result = write();
        if result.is_ok() {
            store.data_mut().evidence = Some(Evidence::DurableAt(revision));
            let resolved = report
                .call_resolve_media_storage_stalled(&mut store)
                .ok()
                .and_then(Result::ok)
                .ok_or(UNAVAILABLE)?;
            if !resolved {
                store.data_mut().finish()?;
            }
        } else {
            store.data_mut().evidence = Some(Evidence::StorageRefused);
            report
                .call_media_storage_stalled(&mut store, Severity::Warning)
                .ok()
                .and_then(Result::ok)
                .ok_or(UNAVAILABLE)?;
        }
        *readable = true;
        result.map_err(|_| "media_cache_storage_stalled".into())
    }
}

impl Drop for Adapter {
    fn drop(&mut self) {
        if let Ok(mut source) = SOURCE.lock() {
            if source.ptr_eq(&Arc::downgrade(&self.0)) {
                *source = Weak::new();
            }
        }
    }
}

/// Only the current local source can supply a bounded WASI snapshot to Fleetview.
fn status() -> Option<&'static str> {
    let source = SOURCE.lock().ok()?.upgrade()?;
    let status = source.status();
    if !SOURCE.lock().ok()?.ptr_eq(&Arc::downgrade(&source)) {
        return None;
    }
    status
}

/// Attach only a successfully sampled status to the local runtime response.
pub fn runtime_info(value: &mut serde_json::Value) {
    if let Some(status) = status() {
        value["whatsapp_media_journal"] = status.into();
    }
}
