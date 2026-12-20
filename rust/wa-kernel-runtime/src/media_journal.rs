//! Composition boundary: the WhatsApp worker verifies eligible plaintext, the
//! cache supplies durable-write evidence, and Journal WASI owns incident policy.
use rusqlite::{Connection, OpenFlags, params};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, Weak};
use wasmtime::component::{Component, HasSelf, Linker};
use wasmtime::{Engine, Store, StoreLimits, StoreLimitsBuilder};

wasmtime::component::bindgen!({path: "../components/journal-pilot/wit", world: "journal"});
use exports::wa::journal::report::Severity;
use wa::journal::state::{Failure, Host, IncidentState};

const UNAVAILABLE: &str = "media_journal_unavailable";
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
    // A reporter sees its generation only. The read export sees a single aggregate warning.
    row: Option<i64>,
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
                "SELECT coalesce(max(revision),0),coalesce(max(occurrences),0)
                 FROM journal WHERE (?1 IS NULL AND pending=0) OR id=?1",
                [self.row],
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
            "UPDATE journal SET revision=?1,occurrences=?2 WHERE id=?4 AND pending=1 AND revision=?3",
            params![next.revision, next.occurrences, previous, self.row],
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
        let row = self.row.ok_or(UNAVAILABLE)?;
        let changed = self
            .db
            .execute(
                "UPDATE journal SET pending=0 WHERE id=?1 AND pending=1",
                [row],
            )
            .map_err(|_| UNAVAILABLE)?;
        if changed != 1 {
            return Err(UNAVAILABLE.into());
        }
        self.db
            .execute("DELETE FROM journal WHERE id=?1 AND occurrences=0", [row])
            .map_err(|_| UNAVAILABLE)?;
        self.db
            .execute_batch("COMMIT")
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
    fn instantiate(&self, db: Connection, row: Option<i64>) -> Option<(Store<State>, Journal)> {
        let engine = engine()?;
        let component = self.component.as_ref()?;
        let mut linker = Linker::new(engine);
        Journal::add_to_linker::<_, HasSelf<_>>(&mut linker, |state| state).ok()?;
        let mut store = Store::new(
            engine,
            State {
                db,
                row,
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
        let pending: bool = db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM journal WHERE pending=1)",
                [],
                |r| r.get(0),
            )
            .ok()?;
        let (mut store, journal) = self.instantiate(db, None)?;
        match journal
            .wa_journal_read()
            .call_open_media_storage_stalled(&mut store)
            .ok()?
            .ok()?
        {
            Some(_) => Some("warning"),
            None if pending => None,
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
            || key
                != format!(
                    "ix/media-cache/{}",
                    value[..32]
                        .iter()
                        .map(|b| format!("{b:02x}"))
                        .collect::<String>()
                )
                .as_bytes()
        {
            return Err("media_journal_invalid_slot".into());
        }
        *readable = false;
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
        // At most 4096 unresolved private fingerprints. No healthy history. The
        // monotonic id also fences a late acknowledgement after delete/recreate.
        db.execute_batch(
            "BEGIN IMMEDIATE;
            CREATE TABLE IF NOT EXISTS journal (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              revision INTEGER NOT NULL CHECK(revision>=0),
              occurrences INTEGER NOT NULL CHECK(occurrences BETWEEN 0 AND revision),
              attempt INTEGER NOT NULL CHECK(typeof(attempt)='integer' AND attempt>0),
              pending INTEGER NOT NULL CHECK(pending IN (0,1)),
              generation BLOB NOT NULL UNIQUE CHECK(length(generation)=32)
            )",
        )
        .map_err(unavailable)?;
        let (row, attempt, revision): (i64, i64, u64) = db
            .query_row(
                "INSERT INTO journal(revision,occurrences,attempt,pending,generation)
             SELECT 0,0,1,1,?1 WHERE EXISTS(SELECT 1 FROM journal WHERE generation=?1)
                OR (SELECT count(*) FROM journal)<4096
             ON CONFLICT(generation) DO UPDATE SET pending=1,attempt=attempt+1
             RETURNING id,attempt,revision",
                [generation],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .map_err(unavailable)?;
        db.execute_batch("COMMIT; BEGIN IMMEDIATE")
            .map_err(unavailable)?;
        // Another process may have superseded this intent between transactions.
        let current: bool = db.query_row(
            "SELECT EXISTS(SELECT 1 FROM journal WHERE id=?1 AND pending=1 AND attempt=?2 AND revision=?3)",
            params![row, attempt, revision], |r| r.get(0)
        ).map_err(unavailable)?;
        if !current {
            return Err(UNAVAILABLE.into());
        }
        let (mut store, journal) = self.0.instantiate(db, Some(row)).ok_or(UNAVAILABLE)?;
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
